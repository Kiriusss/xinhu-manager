// The Mac helper has no clipboard access. Only the parent app uses the
// pasteboard. Commands and notifications travel over its private pipes.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"xinhu/clipboard/link"
)

type store string

var errStorage = errors.New("invalid clipboard credential path")

func (s store) path() (string, error) {
	if s == "" {
		return "", errStorage
	}
	dir := filepath.Join(string(s), "XinhuManager")
	info, err := os.Lstat(dir)
	if err != nil && !os.IsNotExist(err) {
		return "", err
	}
	if err == nil && (!info.IsDir() || info.Mode().Perm()&0022 != 0) {
		return "", errStorage
	}
	return filepath.Join(dir, "clipboard.json"), nil
}

func (s store) load() ([]byte, error) {
	path, err := s.path()
	if err != nil {
		return nil, err
	}
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || info.Size() < 1 || info.Size() > 16384 {
		return nil, errStorage
	}
	return os.ReadFile(path)
}

func (s store) save(data []byte) error {
	path, err := s.path()
	if err != nil {
		return err
	}
	if data == nil {
		err = os.Remove(path)
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	dir := filepath.Dir(path)
	if err = os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	file, err := os.CreateTemp(dir, ".clipboard-*") // mode 0600
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	if _, err = file.Write(data); err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(file.Name(), path)
}

func serve(input io.Reader, output io.Writer, config store) {
	serveWithControl(input, output, config, nil)
}

// The parent optionally provides a private, duplex Unix socket on fd 2.
// This keeps pointer, key, audio and return messages independent of a large
// base64 screenshot on the clipboard pipes. Nothing is logged to stderr.
func serveWithControl(input io.Reader, output io.Writer, config store, control io.ReadWriter) {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	commands := make(chan link.Command, 8)
	read := func(input io.Reader, limit int, fast bool) {
		defer cancel() // EOF or a malformed parent pipe ends every connection
		scanner := bufio.NewScanner(input)
		scanner.Buffer(make([]byte, 4096), limit) // 48 MiB PNG plus base64 and JSON
		for scanner.Scan() {
			var cmd link.Command
			if json.Unmarshal(scanner.Bytes(), &cmd) != nil || (fast && cmd.Op != "bridge") {
				return
			}
			select {
			case commands <- cmd:
			case <-ctx.Done():
				return
			}
		}
	}
	go read(input, (64<<20)+4096, false)
	var fast chan link.Event
	if control != nil {
		go read(control, 32768, true)
		fast = make(chan link.Event, 32)
	}
	stream := func(w io.Writer, events <-chan link.Event) {
		encoder := json.NewEncoder(w)
		for {
			select {
			case <-ctx.Done():
				return
			case e := <-events:
				if encoder.Encode(e) != nil {
					cancel()
					return
				}
			}
		}
	}
	bulk := make(chan link.Event, 3)
	go stream(output, bulk)
	if fast != nil {
		go stream(control, fast)
	}
	link.RunServer(ctx, commands, func(event link.Event) {
		dst := bulk
		if fast != nil && event.Event == "bridge" && event.Kind != "screenshot" {
			dst = fast
		}
		select {
		case dst <- event:
		case <-ctx.Done():
		}
	}, config.load, config.save)
}

func main() {
	base, _ := os.UserConfigDir()
	if os.Getenv("XINHU_CONTROL_SOCKET") == "2" {
		serveWithControl(os.Stdin, os.Stdout, store(base), os.Stderr)
	} else {
		serve(os.Stdin, os.Stdout, store(base))
	}
}
