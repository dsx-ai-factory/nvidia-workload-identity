// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

package signingkey

import (
	"crypto"
	_ "crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"fmt"
	"strings"

	"github.com/go-jose/go-jose/v4"
)

// ParsePrivatePEM parses a private signing key and derives its RFC 7638 key ID.
func ParsePrivatePEM(encoded string) (jose.JSONWebKey, error) {
	block, rest := pem.Decode([]byte(encoded))
	if block == nil {
		return jose.JSONWebKey{}, fmt.Errorf("decode PEM")
	}
	if len(rest) != 0 {
		return jose.JSONWebKey{}, fmt.Errorf("PEM contains trailing data")
	}

	var key any
	var err error
	switch block.Type {
	case "EC PRIVATE KEY":
		key, err = x509.ParseECPrivateKey(block.Bytes)
	case "RSA PRIVATE KEY":
		key, err = x509.ParsePKCS1PrivateKey(block.Bytes)
	case "PRIVATE KEY":
		key, err = x509.ParsePKCS8PrivateKey(block.Bytes)
	default:
		return jose.JSONWebKey{}, fmt.Errorf("unsupported PEM block type %q", block.Type)
	}
	if err != nil {
		return jose.JSONWebKey{}, fmt.Errorf("parse %s: %w", block.Type, err)
	}

	private := jose.JSONWebKey{Key: key}
	if !private.Valid() || private.IsPublic() {
		return jose.JSONWebKey{}, fmt.Errorf("invalid private JWK")
	}
	private.KeyID, err = publicKeyID(private.Public())
	if err != nil {
		return jose.JSONWebKey{}, err
	}
	return private, nil
}

func parsePublicPEM(encoded string, algorithm jose.SignatureAlgorithm) (jose.JSONWebKey, error) {
	block, rest := pem.Decode([]byte(encoded))
	// Decode can skip text before a valid block, including malformed PEM blocks.
	if block == nil || block.Type != "PUBLIC KEY" || !strings.HasPrefix(encoded, "-----BEGIN PUBLIC KEY-----") || strings.Count(encoded, "-----BEGIN ") != 1 {
		return jose.JSONWebKey{}, fmt.Errorf("expected a PUBLIC KEY PEM block")
	}
	if len(rest) != 0 {
		return jose.JSONWebKey{}, fmt.Errorf("PEM contains trailing data")
	}
	material, err := x509.ParsePKIXPublicKey(block.Bytes)
	if err != nil {
		return jose.JSONWebKey{}, fmt.Errorf("parse public key: %w", err)
	}
	public := jose.JSONWebKey{Key: material, Algorithm: string(algorithm), Use: "sig"}
	public.KeyID, err = publicKeyID(public)
	if err != nil {
		return jose.JSONWebKey{}, err
	}
	if err := Validate(&public, true); err != nil {
		return jose.JSONWebKey{}, err
	}
	return public, nil
}

func publicKeyID(public jose.JSONWebKey) (string, error) {
	thumbprint, err := public.Thumbprint(crypto.SHA256)
	if err != nil {
		return "", fmt.Errorf("compute public JWK thumbprint: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(thumbprint), nil
}
