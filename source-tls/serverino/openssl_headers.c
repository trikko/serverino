#define OPENSSL_NO_DEPRECATED
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/bio.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/evp.h>

// Deprecated in OpenSSL 4.1 (so hidden by OPENSSL_NO_DEPRECATED), but still in libcrypto
#ifdef OPENSSL_NO_DEPRECATED_4_1
int X509_check_host(const X509 *x, const char *chk, size_t chklen, unsigned int flags, char **peername);
#endif

enum {
    D_SSL_FILETYPE_PEM = SSL_FILETYPE_PEM,
    D_SSL_ERROR_WANT_READ = SSL_ERROR_WANT_READ,
    D_SSL_ERROR_WANT_WRITE = SSL_ERROR_WANT_WRITE,
    D_SSL_TLSEXT_ERR_OK = SSL_TLSEXT_ERR_OK,
    D_SSL_CTRL_MODE = SSL_CTRL_MODE
};

// SSL_CTX_set_mode() is a macro: these are its arguments.
// (long: SSL_MODE_* are unsigned long constants)
static const long D_SSL_MODE_ENABLE_PARTIAL_WRITE = SSL_MODE_ENABLE_PARTIAL_WRITE;
static const long D_SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER = SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER;

