// Read Claude Code's persisted unread-session list from an in-memory snapshot.
// Chromium continues to own its database and lock throughout the read.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"unicode/utf16"

	"github.com/syndtr/goleveldb/leveldb"
	"github.com/syndtr/goleveldb/leveldb/opt"
	"github.com/syndtr/goleveldb/leveldb/storage"
	"github.com/syndtr/goleveldb/leveldb/util"
)

func snapshot(dir string) (storage.Storage, error) {
	current, err := os.ReadFile(filepath.Join(dir, "CURRENT"))
	if err != nil {
		return nil, err
	}
	manifest := strings.TrimSpace(string(current))
	if !strings.HasPrefix(manifest, "MANIFEST-") {
		return nil, errors.New("invalid manifest name")
	}
	number, err := strconv.ParseInt(strings.TrimPrefix(manifest, "MANIFEST-"), 10, 64)
	if err != nil {
		return nil, err
	}
	files, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	mem := storage.NewMemStorage()
	for _, file := range files {
		name := file.Name()
		fd := storage.FileDesc{Type: storage.TypeManifest, Num: number}
		if name != manifest {
			ext := filepath.Ext(name)
			switch ext {
			case ".log":
				fd.Type = storage.TypeJournal
			case ".ldb", ".sst":
				fd.Type = storage.TypeTable
			default:
				continue
			}
			num, parseErr := strconv.ParseInt(strings.TrimSuffix(name, ext), 10, 64)
			if parseErr != nil {
				continue
			}
			fd.Num = num
		}
		content, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			return nil, err
		}
		fileCopy, err := mem.Create(fd)
		if err != nil {
			return nil, err
		}
		_, err = fileCopy.Write(content)
		fileCopy.Close()
		if err != nil {
			return nil, err
		}
	}
	return mem, mem.SetMeta(storage.FileDesc{Type: storage.TypeManifest, Num: number})
}

func decodeString(b []byte) []byte {
	if len(b) < 1 {
		return nil
	}
	if b[0] == 1 {
		return b[1:]
	}
	if b[0] != 0 || len(b)%2 != 1 {
		return nil
	}
	units := make([]uint16, (len(b)-1)/2)
	for i := range units {
		units[i] = uint16(b[1+2*i]) | uint16(b[2+2*i])<<8
	}
	return []byte(string(utf16.Decode(units)))
}

func unread(dir string) ([]string, error) {
	mem, err := snapshot(dir)
	if err != nil {
		return nil, err
	}
	defer mem.Close()
	db, err := leveldb.Open(mem, &opt.Options{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	defer db.Close()
	it := db.NewIterator(util.BytesPrefix([]byte("_https://claude.ai\x00")), nil)
	defer it.Release()
	ids := []string{}
	for it.Next() {
		if !bytes.Contains(it.Key(), []byte("epitaxy-unread-v1")) {
			continue
		}
		var value struct {
			State struct {
				Unread   []string `json:"unreadIds"`
				Explicit []string `json:"explicitUnreadIds"`
			} `json:"state"`
		}
		err = json.Unmarshal(decodeString(it.Value()), &value)
		if err != nil {
			return nil, err
		}
		ids = append(ids, value.State.Unread...)
		ids = append(ids, value.State.Explicit...)
	}
	return ids, it.Error()
}
func main() {
	home, err := os.UserHomeDir()
	if err != nil {
		os.Exit(1)
	}
	ids, err := unread(filepath.Join(home, "Library/Application Support/Claude/Local Storage/leveldb"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "Claude unread state unavailable:", err)
		os.Exit(1)
	}
	json.NewEncoder(os.Stdout).Encode(ids)
}
