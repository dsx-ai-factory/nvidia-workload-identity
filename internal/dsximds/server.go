// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

package dsximds

import (
	"context"
	"fmt"
	"net/http"
	"time"

	"cel.dev/cel-go/cel"
	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/spiffe/go-spiffe/v2/spiffeid"
	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"

	"dsx-identity/internal/dsxidentity"
)

type Verifier struct {
	trustDomain   spiffeid.TrustDomain
	tokenVerifier *oidc.IDTokenVerifier
	subjectMatch  cel.Program
}

func NewVerifier(ctx context.Context, issuer, audience string, trustDomain spiffeid.TrustDomain, jwksURL string, timeout time.Duration, subjectMatch *string) (*Verifier, error) {
	if audience == "" {
		return nil, fmt.Errorf("audience is required")
	}
	if err := dsxidentity.ValidateIssuer(issuer); err != nil {
		return nil, err
	}
	if trustDomain.IsZero() {
		return nil, fmt.Errorf("trust domain is required")
	}
	matcher, err := compileSubjectMatch(subjectMatch)
	if err != nil {
		return nil, err
	}
	ctx = oidc.ClientContext(ctx, newRemoteHTTPClient(timeout))
	// Issuer, audience, accepted algorithms, and keys are invariant across tokens.
	// Public JWKS can verify only the supported asymmetric algorithms listed here.
	tokenVerifier := oidc.NewVerifier(issuer, oidc.NewRemoteKeySet(ctx, jwksURL), &oidc.Config{
		ClientID: audience,
		SupportedSigningAlgs: []string{
			oidc.RS256, oidc.RS384, oidc.RS512,
			oidc.ES256, oidc.ES384, oidc.ES512,
			oidc.PS256, oidc.PS384, oidc.PS512,
			oidc.EdDSA,
		},
	})
	return &Verifier{
		trustDomain:   trustDomain,
		tokenVerifier: tokenVerifier,
		subjectMatch:  matcher,
	}, nil
}

func compileSubjectMatch(configured *string) (cel.Program, error) {
	expression := "subject_path.matches('^/(bm|vm)/[^/]+(/role/[^/]+)?$')"
	if configured != nil {
		expression = *configured
	}
	env, err := cel.NewEnv(cel.Variable("subject_path", cel.StringType))
	if err != nil {
		return nil, err
	}
	ast, issues := env.Compile(expression)
	if issues.Err() != nil {
		return nil, fmt.Errorf("compile subject_match: %w", issues.Err())
	}
	if !ast.OutputType().IsExactType(cel.BoolType) {
		return nil, fmt.Errorf("subject_match must return bool, got %s", ast.OutputType())
	}
	return env.Program(ast, cel.EvalOptions(cel.OptOptimize), cel.CostLimit(10000))
}

func newRemoteHTTPClient(timeout time.Duration) *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	return &http.Client{Transport: otelhttp.NewTransport(transport), Timeout: timeout}
}

func (v *Verifier) Verify(ctx context.Context, rawToken string) (spiffeid.ID, error) {
	token, err := v.tokenVerifier.Verify(ctx, rawToken)
	if err != nil {
		return spiffeid.ID{}, fmt.Errorf("verify attestation token: %w", err)
	}

	subject, err := spiffeid.FromString(token.Subject)
	if err != nil {
		return spiffeid.ID{}, fmt.Errorf("parse host subject: %w", err)
	}
	parsedSubject, err := dsxidentity.Parse(subject)
	if err != nil {
		return spiffeid.ID{}, fmt.Errorf("parse host subject: %w", err)
	}
	matched, _, err := v.subjectMatch.Eval(map[string]any{"subject_path": subject.Path()})
	if err != nil {
		return spiffeid.ID{}, fmt.Errorf("evaluate subject_match: %w", err)
	}
	if matched.Value() != true {
		return spiffeid.ID{}, fmt.Errorf("attestation subject path %q rejected by subject_match", subject.Path())
	}

	// Workload registrations use the same parent for all allowed paths of a resource.
	agentID, err := spiffeid.FromSegments(v.trustDomain,
		"spire", "agent", "dsx_imds", "tenant", parsedSubject.Tenant, string(parsedSubject.ResourceType), parsedSubject.ResourceID)
	if err != nil {
		return spiffeid.ID{}, fmt.Errorf("build host agent ID: %w", err)
	}
	return agentID, nil
}
