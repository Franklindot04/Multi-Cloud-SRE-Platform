package platform

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// Env reads validated settings from environment variables and collects every problem,
// so a bad configuration is reported in one go.
type Env struct {
	lookup func(string) (string, bool)
	errs   []error
}

// NewEnv reads from the process environment.
func NewEnv() *Env { return &Env{lookup: os.LookupEnv} }

// NewEnvFrom reads from a map, for tests.
func NewEnvFrom(m map[string]string) *Env {
	return &Env{lookup: func(k string) (string, bool) { v, ok := m[k]; return v, ok }}
}

// Fail records a problem found by the caller, such as two settings that do not fit together.
func (e *Env) Fail(format string, args ...any) { e.errs = append(e.errs, fmt.Errorf(format, args...)) }

// String returns the variable or def when unset or empty.
func (e *Env) String(key, def string) string {
	if v, ok := e.lookup(key); ok && strings.TrimSpace(v) != "" {
		return strings.TrimSpace(v)
	}
	return def
}

// Int returns an integer in [min, max].
func (e *Env) Int(key string, def, min, max int) int {
	v, ok := e.lookup(key)
	if !ok || strings.TrimSpace(v) == "" {
		return def
	}
	n, err := strconv.Atoi(strings.TrimSpace(v))
	if err != nil || n < min || n > max {
		e.Fail("%s must be an integer between %d and %d, got %q", key, min, max, v)
		return def
	}
	return n
}

// URL returns an http(s) URL without a trailing slash.
func (e *Env) URL(key, def string) string {
	v := strings.TrimRight(e.String(key, def), "/")
	if !strings.HasPrefix(v, "http://") && !strings.HasPrefix(v, "https://") {
		e.Fail("%s must start with http:// or https://, got %q", key, v)
	}
	return v
}

// OneOf returns a value that must be in allowed.
func (e *Env) OneOf(key, def string, allowed ...string) string {
	v := e.String(key, def)
	for _, a := range allowed {
		if v == a {
			return v
		}
	}
	e.Fail("%s must be one of %s, got %q", key, strings.Join(allowed, ", "), v)
	return def
}

// Err returns all collected problems, or nil.
func (e *Env) Err() error { return errors.Join(e.errs...) }
