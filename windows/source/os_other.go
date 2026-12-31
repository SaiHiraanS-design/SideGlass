//go:build !windows

package main

// Only for testing on other systems.

import (
	"fmt"
	"os/exec"
)

func lockWindow(int, bool) {}

func hideWindow(int, bool) {}

func screens() int { return 2 }

func steadyWiFi() func() { return func() {} }

func alert(s string) { fmt.Println(s) }

func browser() string { f, _ := exec.LookPath("google-chrome"); return f }
