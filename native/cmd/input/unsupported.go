//go:build !windows && !linux

package main

func probe() status               { return status{} }
func openDriver() (driver, error) { return nil, denied }
