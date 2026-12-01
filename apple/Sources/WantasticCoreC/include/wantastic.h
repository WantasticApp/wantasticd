// C interface of the Go core (internal/applecore), built as libwantastic.a.
// Must match the //export functions there exactly; see CONTRACT.md A.2.
#ifndef WANTASTIC_CORE_H
#define WANTASTIC_CORE_H

typedef void (*wt_event_cb)(const char *kind);

char *wt_start(const char *configJSON, int tunFD, const char *stateDir);
void wt_stop(void);
char *wt_request(const char *requestJSON);
char *wt_network_settings(void);
void wt_set_event_callback(wt_event_cb cb);
void wt_free(char *p);

#endif
