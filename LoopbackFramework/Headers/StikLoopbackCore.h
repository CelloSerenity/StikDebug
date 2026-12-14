#ifndef STIK_LOOPBACK_CORE_H
#define STIK_LOOPBACK_CORE_H

#include <stdint.h>

typedef struct StikLoopbackServer StikLoopbackServer;

char *stik_loopback_generate_identity(void);
char *stik_loopback_profile(const char *identity, uint16_t port);
StikLoopbackServer *stik_loopback_start(const char *identity, uint16_t port, char **error);
StikLoopbackServer *stik_loopback_start_shared(char **error);
void stik_loopback_stop(StikLoopbackServer *server);
uint64_t stik_loopback_reflected_packets(const StikLoopbackServer *server);
char *stik_loopback_check(void);
void stik_loopback_free(StikLoopbackServer *server);
void stik_loopback_free_string(char *value);

#endif
