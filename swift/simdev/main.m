// simdev: runs inside the iOS simulator (xcrun simctl spawn) for things only the guest can do.
//   simdev hinge                    print the hinge angle (CoreMotion; iPhone Duo)
//   simdev stats [MATCH] [sec]      per-process CPU %, memory footprint, cycles, instructions, energy
//   simdev swap DEG [sec]           fold through SpringBoard's display test service (iPhone Duo), as
//                                   ChrisThoma/devicehubctl (MIT) does; needs com.apple.springboard.sbdisplay.service
// Stats use proc_pid_rusage, which needs no root for our own processes. Hinge angle and rotation events
// go through dtuhidd (simhid); the display handoff of a fold goes through `swap`, which keeps touch routing.
#import <Foundation/Foundation.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <dlfcn.h>
// libproc ships in the simulator's libSystem but its header is not in the iOS SDK.
#define PROC_PIDPATHINFO_MAXSIZE 4096
extern int proc_listallpids(void *buffer, int buffersize);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern int proc_name(int pid, void *buffer, uint32_t buffersize);
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);
#include <mach/mach_time.h>

@interface CMAngle : NSObject
- (float)angleDegrees;
@end
@interface CMAngleManager : NSObject
+ (BOOL)isAvailable;
- (void)startAngleUpdatesToQueue:(NSOperationQueue *)q handler:(void (^)(CMAngle *))h;
- (void)stopAngleUpdates;
@end

static double hingeAngle(void) {
  if (![NSClassFromString(@"CMAngleManager") isAvailable]) return -1;  // no hinge sensor on this device
  CMAngleManager *m = [NSClassFromString(@"CMAngleManager") new];
  __block double degrees = -1;
  dispatch_semaphore_t got = dispatch_semaphore_create(0);
  [m startAngleUpdatesToQueue:[NSOperationQueue new] handler:^(CMAngle *a) { degrees = a.angleDegrees; dispatch_semaphore_signal(got); }];
  dispatch_semaphore_wait(got, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
  [m stopAngleUpdates];
  return degrees;
}

typedef struct { pid_t pid; char name[64]; struct rusage_info_v6 ru; } Sample;

static pid_t parentOf(pid_t pid) {
  struct kinfo_proc kp; size_t len = sizeof kp; int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
  return sysctl(mib, 4, &kp, &len, NULL, 0) == 0 && len > 0 ? kp.kp_eproc.e_ppid : 0;
}
// This simulator's launchd_sim: the nearest ancestor of this process by that name. Every process of
// this device descends from it (several booted simulators share the host's process table).
static pid_t simLaunchd(void) {
  for (pid_t p = getppid(); p > 1; p = parentOf(p)) {
    char name[64] = {0}; proc_name(p, name, sizeof name);
    if (!strcmp(name, "launchd_sim")) return p;
  }
  return 0;
}
static int descends(pid_t pid, pid_t root) {
  for (int hops = 0; pid > 1 && hops < 32; hops++, pid = parentOf(pid)) if (pid == root) return 1;
  return 0;
}

static int sample(Sample *out, int max, const char *match) {
  static pid_t root = -1;
  if (root < 0) root = simLaunchd();
  pid_t pids[4096];
  int n = proc_listallpids(pids, sizeof pids), count = 0;
  for (int i = 0; i < n && count < max; i++) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (pids[i] == getpid() || !descends(pids[i], root)) continue;
    if (proc_pidpath(pids[i], path, sizeof path) <= 0) continue;
    Sample *s = &out[count];
    s->pid = pids[i];
    proc_name(pids[i], s->name, sizeof s->name);
    if (match && *match && !strcasestr(s->name, match) && !strcasestr(path, match)) continue;
    if (proc_pid_rusage(pids[i], RUSAGE_INFO_V6, (rusage_info_t *)&s->ru) != 0) continue;
    count++;
  }
  return count;
}

typedef struct { long long w[8]; } Swap;   // SBFDisplayToolSwapSettings, 64 bytes, filled by SpringBoardFoundation's own parser
@interface SBSDisplayToolServiceConnection : NSObject
- (void)swapDisplayWithSettings:(Swap)s completionHandler:(void (^)(NSError *))c;
- (void)unlockForTestingWithCompletion:(void (^)(void))c;
@end
static int swapDisplay(double degrees, double seconds) {
  dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
  void *foundation = dlopen("/System/Library/PrivateFrameworks/SpringBoardFoundation.framework/SpringBoardFoundation", RTLD_NOW);
  BOOL (*parse)(NSArray *, Swap *, NSError **) = foundation ? dlsym(foundation, "SBFDisplayToolSwapSettingsFromArguments") : NULL;
  Class connection = NSClassFromString(@"SBSDisplayToolServiceConnection");
  if (!parse || !connection) { fprintf(stderr, "simdev: this runtime has no display test service\n"); return 3; }
  NSArray *args = @[[NSString stringWithFormat:@"-position=%.6f", degrees / 180], [NSString stringWithFormat:@"-duration=%g", seconds], @"-wait"];
  Swap settings = {0}; NSError *error = nil;
  if (!parse(args, &settings, &error)) { fprintf(stderr, "simdev: %s\n", error.localizedDescription.UTF8String); return 2; }
  SBSDisplayToolServiceConnection *c = [connection new];
  for (int tries = 0; tries < 180; tries++) {   // SpringBoard may still be finishing a previous swap (seen: over a minute after quick fold-unfold-fold)
    __block NSError *result = nil; dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [c swapDisplayWithSettings:settings completionHandler:^(NSError *e) { result = e; dispatch_semaphore_signal(done); }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC))) { fprintf(stderr, "simdev: SpringBoard didn't answer\n"); return 1; }
    error = result;
    if (!error || ![error.localizedDescription containsString:@"in flight"]) break;
    usleep(500000);
  }
  if (error) { fprintf(stderr, "simdev: %s\n", error.localizedDescription.UTF8String); return 1; }
  // The test lock outlives the swap and blocks DeviceHub's own pose buttons; release it.
  dispatch_semaphore_t unlocked = dispatch_semaphore_create(0);
  [c unlockForTestingWithCompletion:^{ dispatch_semaphore_signal(unlocked); }];
  dispatch_semaphore_wait(unlocked, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
  return 0;
}

int main(int argc, char **argv) { @autoreleasepool {
  if (argc >= 3 && !strcmp(argv[1], "swap")) return swapDisplay(atof(argv[2]), argc > 3 ? atof(argv[3]) : 1);
  if (argc < 2) { fprintf(stderr, "usage: simdev hinge | stats [MATCH] [sec]\n"); return 2; }
  if (!strcmp(argv[1], "hinge")) {
    double a = hingeAngle();
    if (a < 0) { fprintf(stderr, "simdev: no hinge on this device\n"); return 1; }
    printf("%.1f\n", a); return 0;
  }
  if (!strcmp(argv[1], "stats")) {
    const char *match = argc > 2 && *argv[2] ? argv[2] : NULL;
    double secs = argc > 3 ? atof(argv[3]) : 1;
    static Sample a[2048], b[2048];
    int na = sample(a, 2048, match);
    uint64_t t0 = mach_absolute_time();
    usleep((useconds_t)(secs * 1e6));
    int nb = sample(b, 2048, match);
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double wallNs = (double)(mach_absolute_time() - t0) * tb.numer / tb.denom;
    printf("%-26s %6s %7s %9s %8s %8s %9s\n", "process", "pid", "cpu%", "mem MB", "Gcycles", "Ginstr", "energy mJ");
    double totalCpu = 0, totalMem = 0;
    typedef struct { Sample *s; double cpu, mem, cyc, ins, mj; } Row;
    static Row rows[2048]; int nr = 0;
    for (int j = 0; j < nb; j++) {
      Sample *s = &b[j], *p = NULL;
      for (int i = 0; i < na; i++) if (a[i].pid == s->pid) { p = &a[i]; break; }
      if (!p) continue;
      // ri_user_time / ri_system_time are in mach absolute time units.
      double cpuNs = (double)((s->ru.ri_user_time + s->ru.ri_system_time) - (p->ru.ri_user_time + p->ru.ri_system_time)) * tb.numer / tb.denom;
      Row r = {s, 100 * cpuNs / wallNs, s->ru.ri_phys_footprint / 1048576.0, (s->ru.ri_cycles - p->ru.ri_cycles) / 1e9,
               (s->ru.ri_instructions - p->ru.ri_instructions) / 1e9, (s->ru.ri_energy_nj - p->ru.ri_energy_nj) / 1e6};
      totalCpu += r.cpu; totalMem += r.mem; rows[nr++] = r;
    }
    qsort_b(rows, nr, sizeof(Row), ^int(const void *x, const void *y) {
      const Row *l = x, *r = y; double d = (r->cpu - l->cpu) * 1000 + (r->mem - l->mem); return d > 0 ? 1 : d < 0 ? -1 : 0; });
    for (int i = 0; i < nr && (match || i < 12); i++)
      printf("%-26.26s %6d %7.1f %9.1f %8.2f %8.2f %9.1f\n", rows[i].s->name, rows[i].s->pid, rows[i].cpu, rows[i].mem, rows[i].cyc, rows[i].ins, rows[i].mj);
    printf("%-26s %6s %7.1f %9.1f   (%d processes, %.1fs window)\n", "total", "", totalCpu, totalMem, nb, secs);
    return 0;
  }
  fprintf(stderr, "simdev: unknown command %s\n", argv[1]);
  return 2;
} }
