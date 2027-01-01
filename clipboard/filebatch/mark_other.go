//go:build !darwin && !windows

package filebatch

import "os"

func markReceived(file *os.File) {}
