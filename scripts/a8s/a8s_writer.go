//go:build windows && amd64

// a8s-writer calls the x64 authoring library installed with the A8S tools.
package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"syscall"
	"time"
	"unsafe"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(arguments []string) error {
	if len(arguments) != 2 {
		return errors.New("usage: a8s-writer.exe <Windows staging path> <cover OID>")
	}
	staging := filepath.Clean(arguments[0])
	if !filepath.IsAbs(staging) || len(staging) > 180 {
		return errors.New("staging must be a short absolute Windows path")
	}
	for _, c := range staging {
		if c < 32 || c > 126 {
			return errors.New("the SDK requires an ASCII staging path")
		}
	}
	cover, err := strconv.ParseUint(arguments[1], 10, 32)
	if err != nil || cover == 0 {
		return errors.New("cover OID must be a positive decimal integer")
	}
	options := []string{"oids.tsv", "games.tsv", "audio", "libnobV3.dll"}
	for _, name := range options {
		path := filepath.Join(staging, name)
		info, err := os.Stat(path)
		if err != nil {
			return err
		}
		if info.IsDir() != (name == "audio") {
			return fmt.Errorf("unexpected file type: %s", path)
		}
	}
	output := filepath.Join(staging, "result.nob")
	if _, err := os.Lstat(output); !errors.Is(err, os.ErrNotExist) {
		return errors.New("the staging output must not already exist")
	}
	if err := os.Chdir(staging); err != nil {
		return err
	}
	lib := syscall.NewLazyDLL(filepath.Join(staging, "libnobV3.dll"))
	generate := lib.NewProc("generate_cover_oid")
	if err := generate.Find(); err != nil {
		return err
	}

	var status [4096]byte
	var returnedCovers [64]uint32
	var args [26]uintptr
	var pinned runtime.Pinner
	defer pinned.Unpin()
	pinned.Pin(&status[0])
	pinned.Pin(&returnedCovers[0])
	setText := func(index int, value string) {
		// Empty SDK key buffers are fixed-width, even when the first byte is 0.
		input := append([]byte(value), make([]byte, 64)...)
		pinned.Pin(&input[0])
		args[index] = uintptr(unsafe.Pointer(&input[0]))
	}
	args[0] = uintptr(unsafe.Pointer(&status[0]))
	setText(1, filepath.Join(staging, "oids.tsv"))
	setText(2, filepath.Join(staging, "games.tsv"))
	setText(12, filepath.Join(staging, "audio"))
	setText(15, output)
	setText(16, "")
	setText(17, "")
	setText(18, time.Now().Format("20060102"))
	args[21] = uintptr(cover)
	setText(22, "")
	args[23] = uintptr(unsafe.Pointer(&returnedCovers[0]))
	generate.Call(args[:]...)
	code := int32(binary.LittleEndian.Uint32(status[:4]))
	if code != 0 {
		message, _, _ := bytes.Cut(status[4:], []byte{0})
		return fmt.Errorf("A8S SDK error %d: %s", code, bytes.ToValidUTF8(message, []byte("?")))
	}
	info, err := os.Stat(output)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() == 0 {
		return errors.New("the SDK did not produce a NOB file")
	}
	fmt.Printf("OK: %s (%d bytes)\n", output, info.Size())
	return nil
}
