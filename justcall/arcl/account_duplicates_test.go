package arcl

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadAccountsRejectsDuplicateCanonicalNumber(t *testing.T) {
	path := filepath.Join(t.TempDir(), "accounts.json")
	for _, body := range []string{
		`{"accounts":[{"mobile":"13800000001","country_code":"86"},{"mobile":"13800000001","country_code":"+86","e164":"8613800000001"}]}`,
		`{"accounts":[{"mobile":"13800000001","country_code":"86"},{"mobile":"13800000001","country_code":"86","user_id":"+8613800000001"}]}`,
	} {
		if err := os.WriteFile(path, []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := LoadAccounts(path); err == nil || !strings.Contains(err.Error(), "duplicate account") {
			t.Fatalf("expected duplicate rejection, got %v", err)
		}
	}
	if err := os.WriteFile(path, []byte(`{"accounts":[{"mobile":"13800000001","country_code":"86"},{"mobile":"13800000002","country_code":"86"}]}`), 0600); err != nil {
		t.Fatal(err)
	}
	if accounts, err := LoadAccounts(path); err != nil || len(accounts) != 2 {
		t.Fatalf("distinct accounts must load: %v", err)
	}
}
