/*
 * SPDX-License-Identifier: LicenseRef-MITNC-1.0
 * Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
 *
 * ac-clamshell-keepawake
 *
 * Native macOS LaunchDaemon that manages `pmset -a disablesleep` based on
 * power source and user configuration:
 *   - mode=auto       : AC -> disablesleep=1, Battery -> disablesleep=0 (with debounce)
 *   - mode=always_on  : always disablesleep=1
 *   - mode=always_off : always disablesleep=0
 *
 * Event-driven via IOKit power source notifications, system sleep/wake hooks,
 * and Darwin notifications for instant UI <-> daemon synchronization.
 */

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define DEFAULT_CONFIG_PATH "/Library/Application Support/ac-clamshell-keepawake/config.conf"
#define DEFAULT_STATE_DIR   "/Library/Application Support/ac-clamshell-keepawake/state"
#define DEFAULT_STATE_PATH  "/Library/Application Support/ac-clamshell-keepawake/state/state.json"
#define NOTIFY_CONFIG_CHANGED CFSTR("local.ac-clamshell-keepawake.config-changed")
#define NOTIFY_STATE_CHANGED  CFSTR("local.ac-clamshell-keepawake.state-changed")

typedef enum {
    POWER_UNKNOWN = -1,
    POWER_BATTERY = 0,
    POWER_AC = 1
} PowerState;

typedef enum {
    MODE_AUTO = 0,
    MODE_ALWAYS_ON = 1,
    MODE_ALWAYS_OFF = 2
} ControlMode;

static bool g_dry_run = false;
static const char *g_config_path = DEFAULT_CONFIG_PATH;

/* Runtime settings (loaded from config file, with CLI defaults as fallback) */
static ControlMode g_mode = MODE_AUTO;
static bool g_sleep_on_unplug = true;
static double g_unplug_debounce_sec = 3.0;

/* CLI defaults kept so missing keys fall back cleanly */
static bool g_default_sleep_on_unplug = true;
static double g_default_debounce_sec = 3.0;

/* Tracked states */
static int g_applied_disablesleep = -1; /* -1 unknown, 0 off, 1 on */
static PowerState g_last_power_state = POWER_UNKNOWN;
static CFRunLoopTimerRef g_battery_timer = NULL;
static io_connect_t g_root_port = IO_OBJECT_NULL;
static int g_sig_pipe[2] = {-1, -1};

static void log_msg(const char *fmt, ...) {
    time_t now = time(NULL);
    struct tm tm_now;
    localtime_r(&now, &tm_now);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);

    fprintf(stdout, "[%s] ", ts);
    va_list args;
    va_start(args, fmt);
    vfprintf(stdout, fmt, args);
    va_end(args);
    fputc('\n', stdout);
    fflush(stdout);
}

static const char *power_state_str(PowerState state) {
    switch (state) {
        case POWER_AC:      return "AC Power";
        case POWER_BATTERY: return "Battery Power";
        default:            return "Unknown";
    }
}

static const char *mode_str(ControlMode mode) {
    switch (mode) {
        case MODE_AUTO:       return "auto";
        case MODE_ALWAYS_ON:  return "always_on";
        case MODE_ALWAYS_OFF: return "always_off";
        default:              return "auto";
    }
}

static void write_state_snapshot(void) {
    if (g_dry_run) {
        return;
    }
    const char *power_key = (g_last_power_state == POWER_AC) ? "ac" :
                            (g_last_power_state == POWER_BATTERY) ? "battery" : "unknown";
    int sd = (g_applied_disablesleep == 1) ? 1 : 0;

    char json[512];
    int n = snprintf(json, sizeof(json),
                     "{\n"
                     "  \"mode\": \"%s\",\n"
                     "  \"sleepDisabled\": %s,\n"
                     "  \"powerSource\": \"%s\",\n"
                     "  \"sleepOnUnplug\": %s,\n"
                     "  \"debounce\": %.1f,\n"
                     "  \"updatedAt\": %ld\n"
                     "}\n",
                     mode_str(g_mode),
                     sd ? "true" : "false",
                     power_key,
                     g_sleep_on_unplug ? "true" : "false",
                     g_unplug_debounce_sec,
                     (long)time(NULL));
    if (n <= 0 || (size_t)n >= sizeof(json)) {
        return;
    }

    mkdir(DEFAULT_STATE_DIR, 0755);
    char tmp_path[512];
    snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", DEFAULT_STATE_PATH);
    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0644);
    if (fd < 0) {
        return;
    }
    ssize_t written = write(fd, json, (size_t)n);
    (void)written;
    fchmod(fd, 0644);
    close(fd);
    rename(tmp_path, DEFAULT_STATE_PATH);
}

static void post_state_changed(void) {
    write_state_snapshot();
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (center) {
        CFNotificationCenterPostNotification(center, NOTIFY_STATE_CHANGED, NULL, NULL, true);
    }
}

static void trim_whitespace(char *s) {
    if (!s) return;
    char *start = s;
    while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n') {
        start++;
    }
    if (start != s) {
        memmove(s, start, strlen(start) + 1);
    }
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' ||
                       s[len - 1] == '\r' || s[len - 1] == '\n')) {
        s[--len] = '\0';
    }
}

static void load_config(bool verbose) {
    ControlMode new_mode = MODE_AUTO;
    bool new_sleep_on_unplug = g_default_sleep_on_unplug;
    double new_debounce = g_default_debounce_sec;

    /* Refuse symlinks for safety when running as root */
    int fd = open(g_config_path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        if (errno != ENOENT && verbose) {
            log_msg("Config unreadable (%s): %s; using defaults", g_config_path, strerror(errno));
        }
        g_mode = new_mode;
        g_sleep_on_unplug = new_sleep_on_unplug;
        g_unplug_debounce_sec = new_debounce;
        return;
    }

    FILE *fp = fdopen(fd, "r");
    if (!fp) {
        close(fd);
        return;
    }

    char line[256];
    while (fgets(line, sizeof(line), fp)) {
        trim_whitespace(line);
        if (line[0] == '\0' || line[0] == '#') {
            continue;
        }
        char *eq = strchr(line, '=');
        if (!eq) {
            continue;
        }
        *eq = '\0';
        char *key = line;
        char *val = eq + 1;
        trim_whitespace(key);
        trim_whitespace(val);

        if (strcmp(key, "mode") == 0) {
            if (strcmp(val, "auto") == 0) {
                new_mode = MODE_AUTO;
            } else if (strcmp(val, "always_on") == 0) {
                new_mode = MODE_ALWAYS_ON;
            } else if (strcmp(val, "always_off") == 0) {
                new_mode = MODE_ALWAYS_OFF;
            }
        } else if (strcmp(key, "sleep_on_unplug") == 0) {
            new_sleep_on_unplug = (strcmp(val, "1") == 0 || strcmp(val, "true") == 0);
        } else if (strcmp(key, "debounce") == 0) {
            char *endptr = NULL;
            double d = strtod(val, &endptr);
            if (endptr != val && d >= 0.0 && d <= 60.0) {
                new_debounce = d;
            }
        }
    }
    fclose(fp);

    bool changed = (new_mode != g_mode ||
                    new_sleep_on_unplug != g_sleep_on_unplug ||
                    new_debounce != g_unplug_debounce_sec);

    g_mode = new_mode;
    g_sleep_on_unplug = new_sleep_on_unplug;
    g_unplug_debounce_sec = new_debounce;

    if (verbose || changed) {
        log_msg("Config loaded: mode=%s, sleep_on_unplug=%s, debounce=%.1fs",
                mode_str(g_mode),
                g_sleep_on_unplug ? "yes" : "no",
                g_unplug_debounce_sec);
    }
}

static PowerState get_power_state(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) {
        return POWER_UNKNOWN;
    }
    CFStringRef type = IOPSGetProvidingPowerSourceType(info);
    PowerState state = POWER_UNKNOWN;
    if (type) {
        if (CFEqual(type, CFSTR(kIOPSACPowerValue))) {
            state = POWER_AC;
        } else if (CFEqual(type, CFSTR(kIOPSBatteryPowerValue))) {
            state = POWER_BATTERY;
        }
    }
    CFRelease(info);
    return state;
}

static bool is_lid_closed(void) {
    io_registry_entry_t root_domain = IOServiceGetMatchingService(
        kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
    if (root_domain == IO_OBJECT_NULL) {
        return false;
    }

    CFTypeRef val = IORegistryEntryCreateCFProperty(
        root_domain, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    IOObjectRelease(root_domain);

    bool closed = false;
    if (val) {
        if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
            closed = CFBooleanGetValue((CFBooleanRef)val);
        }
        CFRelease(val);
    }
    return closed;
}

static int run_pmset(const char *arg1, const char *arg2, const char *arg3) {
    if (g_dry_run) {
        log_msg("[dry-run] /usr/bin/pmset%s%s%s%s%s%s",
                arg1 ? " " : "", arg1 ? arg1 : "",
                arg2 ? " " : "", arg2 ? arg2 : "",
                arg3 ? " " : "", arg3 ? arg3 : "");
        return 0;
    }

    char *argv[5];
    int i = 0;
    argv[i++] = "/usr/bin/pmset";
    if (arg1) argv[i++] = (char *)arg1;
    if (arg2) argv[i++] = (char *)arg2;
    if (arg3) argv[i++] = (char *)arg3;
    argv[i] = NULL;

    pid_t pid = 0;
    int err = posix_spawn(&pid, "/usr/bin/pmset", NULL, NULL, argv, environ);
    if (err != 0) {
        log_msg("ERROR: posix_spawn(/usr/bin/pmset) failed: %s", strerror(err));
        return -1;
    }

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            log_msg("ERROR: waitpid failed: %s", strerror(errno));
            return -1;
        }
    }

    if (WIFEXITED(status) && WEXITSTATUS(status) == 0) {
        return 0;
    }
    log_msg("ERROR: pmset failed (status=%d)", status);
    return -1;
}

static void cancel_battery_timer(void) {
    if (g_battery_timer) {
        CFRunLoopTimerInvalidate(g_battery_timer);
        CFRelease(g_battery_timer);
        g_battery_timer = NULL;
    }
}

static bool set_disablesleep(int target, const char *reason) {
    if (g_applied_disablesleep == target) {
        return true;
    }
    const char *val_str = target ? "1" : "0";
    log_msg("Setting disablesleep=%s (%s, mode=%s)", val_str, reason, mode_str(g_mode));
    if (run_pmset("-a", "disablesleep", val_str) == 0) {
        g_applied_disablesleep = target;
        return true;
    }
    return false;
}

static void battery_debounce_callback(CFRunLoopTimerRef timer, void *info) {
    (void)timer;
    (void)info;
    cancel_battery_timer();

    if (g_mode != MODE_AUTO) {
        return;
    }

    PowerState current = get_power_state();
    if (current == POWER_BATTERY) {
        bool lid_closed = is_lid_closed();
        g_last_power_state = POWER_BATTERY;
        if (set_disablesleep(0, lid_closed ? "unplug confirmed, lid closed" : "unplug confirmed")) {
            post_state_changed();
            if (g_sleep_on_unplug && lid_closed) {
                log_msg("Lid is closed on battery after unplug: triggering sleepnow");
                run_pmset("sleepnow", NULL, NULL);
            }
        }
    } else if (current == POWER_AC) {
        g_last_power_state = POWER_AC;
        log_msg("Power returned to AC during debounce window; keeping disablesleep=1");
        set_disablesleep(1, "debounce cancelled");
        post_state_changed();
    }
}

static void schedule_battery_transition(void) {
    if (g_battery_timer != NULL) {
        return;
    }
    if (g_unplug_debounce_sec <= 0.0) {
        bool lid_closed = is_lid_closed();
        g_last_power_state = POWER_BATTERY;
        if (set_disablesleep(0, lid_closed ? "unplugged, lid closed" : "unplugged")) {
            post_state_changed();
            if (g_sleep_on_unplug && lid_closed) {
                log_msg("Lid is closed on battery after unplug: triggering sleepnow");
                run_pmset("sleepnow", NULL, NULL);
            }
        }
        return;
    }

    log_msg("Detected switch to Battery Power; waiting %.1fs to confirm (USB-C PD debounce)",
            g_unplug_debounce_sec);
    CFAbsoluteTime fire_time = CFAbsoluteTimeGetCurrent() + g_unplug_debounce_sec;
    g_battery_timer = CFRunLoopTimerCreate(
        kCFAllocatorDefault, fire_time, 0, 0, 0, battery_debounce_callback, NULL);
    if (g_battery_timer) {
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), g_battery_timer, kCFRunLoopDefaultMode);
        post_state_changed();
    } else {
        g_last_power_state = POWER_BATTERY;
        set_disablesleep(0, "unplugged (timer alloc failed)");
    }
}

static void evaluate_policy(const char *reason, bool allow_unplug_debounce) {
    PowerState current = get_power_state();

    if (g_mode == MODE_ALWAYS_ON) {
        cancel_battery_timer();
        g_last_power_state = current;
        set_disablesleep(1, reason);
        post_state_changed();
        return;
    }

    if (g_mode == MODE_ALWAYS_OFF) {
        cancel_battery_timer();
        g_last_power_state = current;
        set_disablesleep(0, reason);
        post_state_changed();
        return;
    }

    /* MODE_AUTO */
    if (current == POWER_AC) {
        cancel_battery_timer();
        g_last_power_state = POWER_AC;
        set_disablesleep(1, reason);
        post_state_changed();
    } else if (current == POWER_BATTERY) {
        if (allow_unplug_debounce && g_last_power_state == POWER_AC) {
            schedule_battery_transition();
        } else {
            cancel_battery_timer();
            g_last_power_state = POWER_BATTERY;
            set_disablesleep(0, reason);
            post_state_changed();
        }
    } else {
        log_msg("Power state unknown (%s); leaving current setting unchanged", reason);
    }
}

static void power_source_callback(void *context) {
    (void)context;
    evaluate_policy("power source event", true);
}

static void config_changed_callback(CFNotificationCenterRef center,
                                    void *observer,
                                    CFNotificationName name,
                                    const void *object,
                                    CFDictionaryRef userInfo) {
    (void)center;
    (void)observer;
    (void)name;
    (void)object;
    (void)userInfo;

    load_config(false);
    /* Force re-evaluation immediately without triggering sleepnow */
    g_applied_disablesleep = -1;
    evaluate_policy("config updated", false);
}

static void system_power_callback(void *refcon, io_service_t service,
                                  natural_t message_type, void *message_arg) {
    (void)refcon;
    (void)service;
    switch (message_type) {
        case kIOMessageCanSystemSleep:
            IOAllowPowerChange(g_root_port, (long)message_arg);
            break;
        case kIOMessageSystemWillSleep:
            cancel_battery_timer();
            IOAllowPowerChange(g_root_port, (long)message_arg);
            break;
        case kIOMessageSystemHasPoweredOn:
            load_config(false);
            g_applied_disablesleep = -1;
            evaluate_policy("system wake", false);
            break;
        default:
            break;
    }
}

static void signal_handler(int sig) {
    (void)sig;
    if (g_sig_pipe[1] >= 0) {
        char byte = 1;
        ssize_t ignored = write(g_sig_pipe[1], &byte, 1);
        (void)ignored;
    }
}

static void sig_pipe_callback(CFFileDescriptorRef fdref, CFOptionFlags flags, void *info) {
    (void)fdref;
    (void)flags;
    (void)info;
    char buf[16];
    while (read(g_sig_pipe[0], buf, sizeof(buf)) > 0) {
    }
    log_msg("Received termination signal; shutting down");
    CFRunLoopStop(CFRunLoopGetCurrent());
}

static int print_status(void) {
    load_config(false);
    PowerState power = get_power_state();
    bool lid = is_lid_closed();

    int sleep_disabled = -1;
    bool got_pmset_output = false;
    FILE *fp = popen("/usr/bin/pmset -g", "r");
    if (fp) {
        char line[256];
        while (fgets(line, sizeof(line), fp)) {
            got_pmset_output = true;
            int val = 0;
            if (sscanf(line, " SleepDisabled %d", &val) == 1) {
                sleep_disabled = val;
                break;
            }
        }
        pclose(fp);
    }
    if (sleep_disabled < 0 && got_pmset_output) {
        sleep_disabled = 0;
    }

    int daemon_pid = -1;
    FILE *pfp = popen("/usr/bin/pgrep -u root -x ac-clamshell-keepawake", "r");
    if (pfp) {
        int pid = 0;
        if (fscanf(pfp, "%d", &pid) == 1 && pid > 0) {
            daemon_pid = pid;
        }
        pclose(pfp);
    }

    printf("Mode           : %s\n", mode_str(g_mode));
    printf("Power Source   : %s\n", power_state_str(power));
    printf("Lid State      : %s\n", lid ? "Closed" : "Open");
    if (sleep_disabled >= 0) {
        printf("SleepDisabled  : %d (%s)\n",
               sleep_disabled,
               sleep_disabled ? "clamshell sleep disabled" : "normal sleep enabled");
    } else {
        printf("SleepDisabled  : unknown\n");
    }
    printf("Unplug Sleep   : %s (debounce %.1fs)\n",
           g_sleep_on_unplug ? "enabled" : "disabled",
           g_unplug_debounce_sec);
    if (daemon_pid > 0) {
        printf("Daemon         : running (pid %d)\n", daemon_pid);
    } else {
        printf("Daemon         : not running\n");
    }
    return 0;
}

static void print_usage(const char *prog) {
    fprintf(stderr,
            "Usage: %s [options]\n"
            "Options:\n"
            "  --status                Print current mode, power, lid, and SleepDisabled status\n"
            "  --dry-run               Monitor events and log actions without calling pmset\n"
            "  --config <path>         Path to config file (default: %s)\n"
            "  --debounce <seconds>    Default delay before battery mode on unplug (default: 3.0)\n"
            "  --no-sleep-on-unplug    Default: do not call 'pmset sleepnow' if unplugged while closed\n"
            "  -h, --help              Show this help message\n",
            prog, DEFAULT_CONFIG_PATH);
}

int main(int argc, char *argv[]) {
    bool show_status = false;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--status") == 0) {
            show_status = true;
        } else if (strcmp(argv[i], "--dry-run") == 0) {
            g_dry_run = true;
        } else if (strcmp(argv[i], "--no-sleep-on-unplug") == 0) {
            g_default_sleep_on_unplug = false;
        } else if (strcmp(argv[i], "--debounce") == 0 && i + 1 < argc) {
            g_default_debounce_sec = atof(argv[++i]);
            if (g_default_debounce_sec < 0.0) g_default_debounce_sec = 0.0;
        } else if (strcmp(argv[i], "--config") == 0 && i + 1 < argc) {
            g_config_path = argv[++i];
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "Unknown option: %s\n", argv[i]);
            print_usage(argv[0]);
            return 1;
        }
    }

    if (show_status) {
        return print_status();
    }

    if (!g_dry_run && geteuid() != 0) {
        fprintf(stderr, "ERROR: must run as root to modify pmset settings (or pass --dry-run / --status).\n");
        return 1;
    }

    /* Setup async-signal-safe termination via self-pipe */
    if (pipe(g_sig_pipe) != 0) {
        perror("pipe");
        return 1;
    }
    for (int i = 0; i < 2; i++) {
        int flags = fcntl(g_sig_pipe[i], F_GETFL, 0);
        fcntl(g_sig_pipe[i], F_SETFL, flags | O_NONBLOCK);
        fcntl(g_sig_pipe[i], F_SETFD, FD_CLOEXEC);
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = signal_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    CFFileDescriptorRef sig_fd = CFFileDescriptorCreate(
        kCFAllocatorDefault, g_sig_pipe[0], false, sig_pipe_callback, NULL);
    CFFileDescriptorEnableCallBacks(sig_fd, kCFFileDescriptorReadCallBack);
    CFRunLoopSourceRef sig_source = CFFileDescriptorCreateRunLoopSource(
        kCFAllocatorDefault, sig_fd, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), sig_source, kCFRunLoopDefaultMode);

    /* Register power source change notifications */
    CFRunLoopSourceRef ps_source = IOPSNotificationCreateRunLoopSource(
        power_source_callback, NULL);
    if (!ps_source) {
        log_msg("ERROR: IOPSNotificationCreateRunLoopSource failed");
        return 1;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), ps_source, kCFRunLoopDefaultMode);

    /* Register Darwin notification for instant UI config updates */
    CFNotificationCenterRef darwin_center = CFNotificationCenterGetDarwinNotifyCenter();
    if (darwin_center) {
        CFNotificationCenterAddObserver(
            darwin_center,
            NULL,
            config_changed_callback,
            NOTIFY_CONFIG_CHANGED,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }

    /* Register system sleep/wake notifications */
    IONotificationPortRef notify_port = NULL;
    io_object_t notifier = IO_OBJECT_NULL;
    g_root_port = IORegisterForSystemPower(
        NULL, &notify_port, system_power_callback, &notifier);
    if (g_root_port != IO_OBJECT_NULL && notify_port != NULL) {
        CFRunLoopAddSource(CFRunLoopGetCurrent(),
                           IONotificationPortGetRunLoopSource(notify_port),
                           kCFRunLoopDefaultMode);
    } else {
        log_msg("WARNING: IORegisterForSystemPower failed; wake re-sync disabled");
    }

    load_config(true);
    log_msg("Started ac-clamshell-keepawake%s (mode=%s, debounce=%.1fs, sleep_on_unplug=%s)",
            g_dry_run ? " [dry-run]" : "",
            mode_str(g_mode),
            g_unplug_debounce_sec,
            g_sleep_on_unplug ? "yes" : "no");

    /* Initial sync at startup */
    evaluate_policy("startup", false);

    CFRunLoopRun();

    /* Cleanup */
    cancel_battery_timer();

    if (darwin_center) {
        CFNotificationCenterRemoveObserver(darwin_center, NULL, NOTIFY_CONFIG_CHANGED, NULL);
    }

    if (g_root_port != IO_OBJECT_NULL) {
        if (notify_port) {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(),
                                  IONotificationPortGetRunLoopSource(notify_port),
                                  kCFRunLoopDefaultMode);
        }
        IODeregisterForSystemPower(&notifier);
        IOServiceClose(g_root_port);
        if (notify_port) {
            IONotificationPortDestroy(notify_port);
        }
    }

    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), ps_source, kCFRunLoopDefaultMode);
    CFRelease(ps_source);

    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), sig_source, kCFRunLoopDefaultMode);
    CFRelease(sig_source);
    CFFileDescriptorInvalidate(sig_fd);
    CFRelease(sig_fd);
    close(g_sig_pipe[0]);
    close(g_sig_pipe[1]);

    return 0;
}
