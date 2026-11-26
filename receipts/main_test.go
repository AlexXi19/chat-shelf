package main

import (
	"path/filepath"
	"reflect"
	"testing"

	"github.com/syndtr/goleveldb/leveldb"
)

func TestUnreadFromLiveDatabase(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "leveldb")
	db, err := leveldb.OpenFile(dir, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	value := append([]byte{1}, []byte(`{"state":{"unreadIds":["a"],"explicitUnreadIds":["b"]}}`)...)
	key := []byte("_https://claude.ai\x00\x01epitaxy-unread-v1")
	if err := db.Put(key, value, nil); err != nil {
		t.Fatal(err)
	}
	ids, err := unread(dir)
	if err != nil || !reflect.DeepEqual(ids, []string{"a", "b"}) {
		t.Fatalf("unexpected unread list %v, error %v", ids, err)
	}
	if _, err := db.Get(key, nil); err != nil {
		t.Fatal(err)
	}
}
