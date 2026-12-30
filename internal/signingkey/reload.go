// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

package signingkey

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"slices"

	"dsx-identity/internal/filewatch"
	"dsx-identity/internal/watch"
)

// Reloader owns file-watching lifetimes and parsing state.
// Its source shares only snapshot data and notifications with readers.
type Reloader struct {
	keysetPath    string
	activeKIDPath string
	initialKeyset []byte
	initialActive []byte
	initialPublic []filewatch.Change
	source        *Source
}

func NewReloader(keysetPath, activeKIDPath string, publicKeyPaths ...string) (*Reloader, error) {
	rawKeyset, err := os.ReadFile(keysetPath)
	if err != nil {
		return nil, fmt.Errorf("read signing keyset: %w", err)
	}
	rawActive, err := os.ReadFile(activeKIDPath)
	if err != nil {
		return nil, fmt.Errorf("read active kid: %w", err)
	}
	public := make([]filewatch.Change, 0, len(publicKeyPaths))
	for _, path := range publicKeyPaths {
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil, fmt.Errorf("read public keyset: %w", err)
		}
		public = append(public, filewatch.Change{Path: path, Contents: raw})
	}
	snapshot, err := parseSigningKeys(rawKeyset, rawActive, public)
	if err != nil {
		return nil, err
	}
	return &Reloader{
		keysetPath:    keysetPath,
		activeKIDPath: activeKIDPath,
		initialKeyset: rawKeyset,
		initialActive: rawActive,
		initialPublic: public,
		source:        newSource(snapshot),
	}, nil
}

func (s *Reloader) Run(ctx context.Context, watcher watch.Watcher[filewatch.Change]) error {
	keyset, active := s.initialKeyset, s.initialActive
	public := slices.Clone(s.initialPublic)
	var lastError string
	err := watcher(ctx, func(change filewatch.Change) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		// Keep the latest contents so another file change can resolve a mismatch.
		switch change.Path {
		case s.keysetPath:
			keyset = change.Contents
		case s.activeKIDPath:
			active = change.Contents
		default:
			i := slices.IndexFunc(public, func(file filewatch.Change) bool { return file.Path == change.Path })
			if i == -1 {
				return nil
			}
			public[i] = change
		}
		snapshot, err := parseSigningKeys(keyset, active, public)
		if err != nil {
			if err.Error() != lastError {
				slog.WarnContext(ctx, "Signing key reload failed, retaining current keys", "error", err)
			}
			lastError = err.Error()
		} else {
			lastError = ""
			s.source.store(snapshot)
			slog.InfoContext(ctx, "Loaded signing keys", "active_kid", snapshot.keyID, "public_key_count", len(snapshot.public))
		}
		return err
	})
	if ctx.Err() != nil {
		return nil
	}
	return err
}

// Source shares snapshots without exposing the reloader runtime.
func (s *Reloader) Source() *Source { return s.source }
