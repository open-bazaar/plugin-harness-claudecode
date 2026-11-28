//go:build unix

package claudecode_test

import "syscall"

func terminatePID(pid int) {
	_ = syscall.Kill(pid, syscall.SIGTERM)
}

func killPID(pid int) {
	_ = syscall.Kill(pid, syscall.SIGKILL)
}
