# TLS test fixtures

These certificate and private-key files are original `basic-cli` test fixtures under the repository's UPL-1.0 license. The keys are public test material and must never secure a real service.

## Files

- `localhost-cert.der` and `localhost-key.der`: self-signed 2048-bit RSA certificate and PKCS#8 key for `CN=localhost` with `DNS:localhost` SAN, valid October 2026 through October 2036 (3650 days).
- `localhost-cert.pem` and `localhost-key.pem`: PEM encodings of the same certificate and key, loaded by `scripts/tls_test_server.py`, `scripts/stream_oracle.py`, and Rust TLS tests in `src/tls.rs`.
- `unrelated-key.der`: a separate 2048-bit RSA key that does not match `localhost-cert.der`. `src/tls.rs` uses it to verify that `DangerAcceptInvalidCerts` still checks handshake signatures.

## Regenerating fixtures

Generate the self-signed certificate and DER files:

```sh
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost \
  -addext basicConstraints=critical,CA:FALSE \
  -addext keyUsage=critical,digitalSignature,keyEncipherment \
  -addext extendedKeyUsage=serverAuth -days 3650 \
  -out localhost-cert.pem -keyout localhost-key.pem
openssl x509 -in localhost-cert.pem -outform DER -out localhost-cert.der
openssl pkcs8 -topk8 -nocrypt -in localhost-key.pem -outform DER -out localhost-key.der
```

Convert DER back to PEM if needed:

```sh
openssl x509 -inform DER -in localhost-cert.der -out localhost-cert.pem
openssl pkcs8 -topk8 -nocrypt -inform DER -in localhost-key.der -out localhost-key.pem
```

Generate the mismatched key:

```sh
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
  | openssl pkcs8 -topk8 -nocrypt -outform DER -out unrelated-key.der
```
