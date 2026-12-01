#ifndef LOG_H
#define LOG_H

extern bool g_verbose;

//
// NOTE: debug_output goes to a file when yabai runs as a service, where stdout is fully buffered;
// stamp and flush every line so the log can be lined up with what happened, as it happens.
//

static inline void
debug_timestamp(void)
{
    struct timeval tv;
    gettimeofday(&tv, NULL);

    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);

    fprintf(stdout, "%02d-%02d %02d:%02d:%02d.%03d ", tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000));
}

static inline void
debug(const char *format, ...)
{
    if (!g_verbose) return;

    debug_timestamp();

    va_list args;
    va_start(args, format);
    vfprintf(stdout, format, args);
    va_end(args);

    fflush(stdout);
}

static inline void
warn(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
}

static inline void
error(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);

    exit(EXIT_FAILURE);
}

static inline void
require(const char *format, ...)
{
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);

    exit(EXIT_SUCCESS);
}

static inline void
debug_message(const char *prefix, char *message)
{
    if (!g_verbose) return;

    debug_timestamp();
    fprintf(stdout, "%s:", prefix);

    for (;*message;) {
        message += fprintf(stdout, " %s", message);
    }

    putc('\n', stdout);
    fflush(stdout);
}

#endif
