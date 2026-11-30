//go:build !linux

package main

func constrainWorkerPrivileges() error { return nil }
