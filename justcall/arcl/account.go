package arcl

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
)

type Account struct {
	Mobile          string
	CountryCode     string
	E164            string
	HTTPToken       string
	PhoneLoginToken string
	SIPPassword     string
	SIPPasswordEnc  string
	DeviceId        string
	AccountId       string
}

func (a Account) URI() string {
	if a.E164 != "" {
		return AccountURI(a.E164)
	}
	return AccountURI("+" + strings.TrimPrefix(a.CountryCode, "+") + a.Mobile)
}

func LoadAccounts(path string) ([]Account, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var parsed struct {
		Accounts []map[string]any `json:"accounts"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return nil, err
	}
	out := make([]Account, 0, len(parsed.Accounts))
	for _, item := range parsed.Accounts {
		account := Account{
			Mobile:          stringField(item, "mobile"),
			CountryCode:     stringField(item, "country_code"),
			E164:            stringField(item, "e164", "user_id"),
			HTTPToken:       stringField(item, "http_token"),
			PhoneLoginToken: stringField(item, "phone_login_token"),
			SIPPassword:     stringField(item, "sip_password"),
			SIPPasswordEnc:  stringField(item, "sip_password_enc"),
			DeviceId:        stringField(item, "device_id", "phone_uuid"),
			AccountId:       stringField(item, "accountid", "accountId"),
		}
		if account.Mobile == "" {
			continue
		}
		out = append(out, account)
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no accounts in %s", path)
	}
	return out, nil
}

func stringField(item map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := item[key]; ok && value != nil {
			return strings.TrimSpace(fmt.Sprint(value))
		}
	}
	return ""
}
