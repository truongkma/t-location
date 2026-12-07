// C interface of rust/tlocation-renew. Build the library with
// rust/tlocation-renew/build-ios.sh; it lands next to this header.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TLR_OK 0
#define TLR_ERR_ARGUMENT 1
#define TLR_ERR_LOGIN 2
#define TLR_ERR_NO_APP_ID 3
#define TLR_ERR_DEVELOPER 4

/// Write a NUL-terminated 2FA code into out_code and return true, or return
/// false to abort. Runs on a background thread and may block.
typedef bool (*tlr_two_factor_cb)(void *ctx, bool sms, const char *last_error,
                                  char *out_code, size_t out_cap);

/// Logs in and downloads the provisioning profile for the App ID equal to
/// bundle_id. Blocks. On TLR_OK free *out_profile with tlr_free_bytes; on
/// failure free *out_error with tlr_free_string.
int32_t tlr_fetch_profile(const char *email, const char *password,
                          const char *anisette_url, const char *storage_dir,
                          const char *bundle_id, tlr_two_factor_cb two_factor,
                          void *ctx, uint8_t **out_profile, size_t *out_len,
                          char **out_error);

void tlr_free_bytes(uint8_t *ptr, size_t len);
void tlr_free_string(char *ptr);
