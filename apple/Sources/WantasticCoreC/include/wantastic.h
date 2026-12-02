// C interface of the Go core (internal/libwantastic), built as libwantastic.a.
// Must match the //export functions there exactly; see
// docs/embed-core-contract.md section 3.
#ifndef WANTASTIC_CORE_H
#define WANTASTIC_CORE_H

typedef void (*wt_event_cb)(const char *kind);
typedef int (*wt_protect_cb)(int fd);

char *wt_start(const char *configJSON, int tunFD, const char *stateDir);
void wt_stop(void);
char *wt_request(const char *requestJSON);
char *wt_network_settings(void);
void wt_set_event_callback(wt_event_cb cb);
char *wt_set_tun(int tunFD);
void wt_set_protect_callback(wt_protect_cb cb);
void wt_free(char *p);

#endif
