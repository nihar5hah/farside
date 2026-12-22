/* Linked instead of the Rust re-signer when Rust isn't installed (project.yml), so Farside builds without it.
   Everything works but Re-sign on iPhone and Update on iPhone, which say what they need, and Connect from Anywhere. */
#include <stdlib.h>
#include <string.h>
#include "include/farside_resign.h"

char *farside_resign(const char *config_json, farside_ask_fn ask, farside_progress_fn progress, void *ctx) {
  (void)config_json; (void)ask; (void)progress; (void)ctx;
  return strdup("{\"ok\":false,\"stage\":\"config\",\"error\":\"This build has no re-signer. Install Rust on your Mac "
                "(see the README), then tap Update from Mac.\"}");
}
void farside_string_free(char *s) { free(s); }
uint16_t farside_tunnel_start(const uint8_t *key, const uint8_t *mac) { (void)key; (void)mac; return 0; }
void farside_tunnel_stop(void) {}
