// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

package signingkey_test

import (
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/go-jose/go-jose/v4"

	"dsx-identity/internal/keytest"
	"dsx-identity/internal/signingkey"
)

func TestRSAPEMAlgorithm(t *testing.T) {
	t.Parallel()

	rsaKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	key, err := signingkey.ParsePrivate(string(pem.EncodeToMemory(&pem.Block{
		Type:  "RSA PRIVATE KEY",
		Bytes: x509.MarshalPKCS1PrivateKey(rsaKey),
	})), jose.PS384)
	if err != nil {
		t.Fatal(err)
	}
	if got := jose.SignatureAlgorithm(key.Algorithm); got != jose.PS384 {
		t.Fatalf("algorithm = %q, want %q", got, jose.PS384)
	}
}

func TestOpenBaoEd25519PEMExport(t *testing.T) {
	t.Parallel()

	// Captured from OpenBao 2.5.2 Transit signing-key export with format=pem.
	const exported = `-----BEGIN PRIVATE KEY-----
MC4CAQAwBQYDK2VwBCIEIMqiR9EufBazVzAuhjsm7BUOy0iemEmUJCqxoN5qddp6
-----END PRIVATE KEY-----`
	_, err := signingkey.ParsePrivate(exported, jose.EdDSA)
	if err != nil {
		t.Fatal(err)
	}
}

func TestRejectInvalidSigningConfiguration(t *testing.T) {
	t.Parallel()

	t.Run("empty keyset", func(t *testing.T) {
		keysetPath, kidPath := keytest.WriteSigningFiles(t, nil, "active")
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("empty keyset was accepted")
		}
	})
	t.Run("duplicate kid", func(t *testing.T) {
		key := keytest.TestJWK(t, "", false)
		keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{key, key}, keytest.SigningKID(t, key))
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("duplicate kid was accepted")
		}
	})
	t.Run("unknown active kid", func(t *testing.T) {
		keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{keytest.TestJWK(t, "", false)}, "missing")
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("unknown active kid was accepted")
		}
	})
	t.Run("incompatible algorithm", func(t *testing.T) {
		key := keytest.TestJWK(t, "", false)
		keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{key}, keytest.SigningKID(t, key))
		if err := os.WriteFile(kidPath, []byte(`{"active_kid":"`+keytest.SigningKID(t, key)+`","alg":"RS256"}`), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("algorithm incompatible with its key was accepted")
		}
	})
	t.Run("public key", func(t *testing.T) {
		key := keytest.TestJWK(t, "", false)
		keysetPath := keytest.WritePEMKeysetFile(t, keytest.PublicKeyPEM(t, key))
		if _, err := signingkey.NewReloader(keysetPath, keytest.WriteActiveKeysetFile(t, keytest.SigningKID(t, key), jose.ES256)); err == nil {
			t.Fatal("public key was accepted")
		}
	})
	t.Run("malformed JSON", func(t *testing.T) {
		keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{keytest.TestJWK(t, "", false)}, "active")
		if err := os.WriteFile(keysetPath, []byte(`{"keys":[`), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("malformed keyset was accepted")
		}
	})
	t.Run("malformed active kid JSON", func(t *testing.T) {
		key := keytest.TestJWK(t, "", false)
		keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{key}, keytest.SigningKID(t, key))
		if err := os.WriteFile(kidPath, []byte(`{"active_kid":`), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("malformed active kid document was accepted")
		}
	})
	t.Run("plain active kid", func(t *testing.T) {
		key := keytest.TestJWK(t, "", false)
		kid := keytest.SigningKID(t, key)
		keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{key}, kid)
		if err := os.WriteFile(kidPath, []byte(kid), 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := signingkey.NewReloader(keysetPath, kidPath); err == nil {
			t.Fatal("plain active kid was accepted")
		}
	})
	t.Run("missing files", func(t *testing.T) {
		dir := t.TempDir()
		if _, err := signingkey.NewReloader(filepath.Join(dir, "missing-keyset"), filepath.Join(dir, "missing-kid")); err == nil {
			t.Fatal("missing signing files were accepted")
		}
	})
}

func TestRejectInvalidPublicKeysets(t *testing.T) {
	t.Parallel()

	active, peer := keytest.TestJWK(t, "", false), keytest.TestJWK(t, "", false)
	keysetPath, kidPath := keytest.WriteSigningFiles(t, []jose.JSONWebKey{active}, keytest.SigningKID(t, active))
	activePEM, peerPEM := keytest.PublicKeyPEM(t, active), keytest.PublicKeyPEM(t, peer)
	activePath := keytest.WritePEMKeysetFile(t, activePEM)
	wrongAlgorithm := keytest.TestJWKForAlgorithm(t, "", jose.ES384, false)
	malformed := filepath.Join(t.TempDir(), "malformed")
	if err := os.WriteFile(malformed, []byte(`{"keys":[`), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		name  string
		paths []string
		want  string
	}{
		{"missing file", []string{malformed + ".missing"}, "read public keyset"},
		{"malformed JSON", []string{malformed}, "parse public keyset"},
		{"empty keys array", []string{activePath, keytest.WritePEMKeysetFile(t, []string{}...)}, "contains no keys"},
		{"missing active key", []string{keytest.WritePEMKeysetFile(t, peerPEM)}, "not found in public keysets"},
		{"duplicate within one file", []string{keytest.WritePEMKeysetFile(t, activePEM, activePEM)}, "duplicate kid"},
		{"duplicate across files", []string{activePath, keytest.WritePEMKeysetFile(t, activePEM)}, "duplicate kid"},
		{"invalid PEM", []string{keytest.WritePEMKeysetFile(t, "invalid")}, "expected a PUBLIC KEY PEM block"},
		{"invalid DER", []string{keytest.WritePEMKeysetFile(t, "-----BEGIN PUBLIC KEY-----\nAQID\n-----END PUBLIC KEY-----\n")}, "parse public key"},
		{"private PEM", []string{keysetPath}, "expected a PUBLIC KEY PEM block"},
		{"trailing data", []string{keytest.WritePEMKeysetFile(t, activePEM+"extra")}, "trailing data"},
		{"leading data", []string{keytest.WritePEMKeysetFile(t, "extra\n"+activePEM)}, "expected a PUBLIC KEY PEM block"},
		{"incompatible algorithm", []string{activePath, keytest.WritePEMKeysetFile(t, keytest.PublicKeyPEM(t, wrongAlgorithm))}, "incompatible with its key"},
	} {
		t.Run(test.name, func(t *testing.T) {
			if _, err := signingkey.NewReloader(keysetPath, kidPath, test.paths...); err == nil || !strings.Contains(err.Error(), test.want) {
				t.Fatalf("error = %v, want %q", err, test.want)
			}
		})
	}
}
