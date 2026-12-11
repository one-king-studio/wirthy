#define MBEDTLS_ALLOW_PRIVATE_ACCESS
/* Which asymmetric primitive dominates a TLS handshake? Measure each directly. */
#include <stdio.h>
#include <string.h>
#include <time.h>
#include "mbedtls/entropy.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/rsa.h"
#include "mbedtls/ecp.h"
#include "mbedtls/ecdsa.h"
#include "mbedtls/sha256.h"
#include "mbedtls/ecdh.h"
#include "psa/crypto.h"

static mbedtls_entropy_context ent; static mbedtls_ctr_drbg_context drbg;
static double now(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec + t.tv_nsec/1e9; }
#define RNG mbedtls_ctr_drbg_random, &drbg

int main(void){
  int i, N=200; double t0; unsigned char hash[32], sig[512]; size_t siglen;
  psa_crypto_init();
  mbedtls_entropy_init(&ent); mbedtls_ctr_drbg_init(&drbg);
  mbedtls_ctr_drbg_seed(&drbg, mbedtls_entropy_func, &ent, NULL, 0);
  memset(hash, 0x2a, sizeof(hash));

  /* --- RSA-2048 sign --- */
  {  mbedtls_rsa_context r; mbedtls_rsa_init(&r);
    mbedtls_rsa_gen_key(&r, RNG, 2048, 65537);
    t0=now(); for(i=0;i<N;i++){ siglen=sizeof(sig);
      mbedtls_rsa_pkcs1_sign(&r, mbedtls_ctr_drbg_random,&drbg, MBEDTLS_MD_SHA256, 32, hash, sig);} 
    printf("RSA-2048 sign       %7.1f us\n", (now()-t0)/N*1e6);
    mbedtls_rsa_free(&r); }

  /* --- ECDSA P-256 sign --- */
  { mbedtls_ecp_keypair k; mbedtls_ecp_keypair_init(&k);
    mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &k, RNG);
    t0=now(); for(i=0;i<N;i++){ siglen=sizeof(sig);
      mbedtls_ecdsa_write_signature(&k, MBEDTLS_MD_SHA256, hash, 32, sig, sizeof(sig), &siglen, RNG); }
    printf("ECDSA P-256 sign    %7.1f us\n", (now()-t0)/N*1e6);
    mbedtls_ecp_keypair_free(&k); }

  /* --- ECDHE: keygen (what each side does) --- */
  { mbedtls_ecp_keypair a; mbedtls_ecp_keypair_init(&a);
    t0=now(); for(i=0;i<N;i++){ mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &a, RNG); }
    printf("ECDHE keygen P-256  %7.1f us\n", (now()-t0)/N*1e6);
    mbedtls_ecp_keypair_free(&a); }

  /* --- ECDH shared secret (what each side does) --- */
  { mbedtls_ecp_keypair a,b; mbedtls_ecp_group g; mbedtls_mpi z;
    mbedtls_ecp_keypair_init(&a); mbedtls_ecp_keypair_init(&b); mbedtls_ecp_group_init(&g); mbedtls_mpi_init(&z);
    mbedtls_ecp_group_load(&g, MBEDTLS_ECP_DP_SECP256R1);
    mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &a, RNG);
    mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, &b, RNG);
    t0=now(); for(i=0;i<N;i++){ mbedtls_ecdh_compute_shared(&g, &z, &b.Q, &a.d, mbedtls_ctr_drbg_random,&drbg); }
    printf("ECDH shared P-256   %7.1f us\n", (now()-t0)/N*1e6);
    mbedtls_ecp_keypair_free(&a); mbedtls_ecp_keypair_free(&b); mbedtls_ecp_group_free(&g); mbedtls_mpi_free(&z); }

  /* --- SHA-256, for scale --- */
  { unsigned char out[32]; t0=now();
    for(i=0;i<10000;i++) mbedtls_sha256(hash, 32, out, 0);
    printf("SHA-256 (32B)       %7.2f us\n", (now()-t0)/10000*1e6); }
  return 0;
}
