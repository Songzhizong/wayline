#pragma once
#include <sys/types.h>
#include <stdbool.h>

typedef enum { TUN_SINGLE, TUN_DUAL, TUN_DEFAULT_IPV4, TUN_CHECK_DEFAULT, TUN_SCOPED_IPV4, TUN_DAILY_IPV4 } TUNScope;
int wayline_tun_start(const char *session, uid_t uid, pid_t parent,
                      const char *appRequirement, const char *coreRequirement, TUNScope scope);
bool wayline_tun_available(pid_t parent);
int wayline_tun_recover_daily(const char *coreRequirement);
int wayline_tun_recover(const char *session, const char *coreRequirement);
