#!/usr/bin/env bash
# Compatibility entry point for older checkouts and local hooks.
exec bash "$(dirname "${BASH_SOURCE[0]}")/check_engineering_guards.sh" "$@"
