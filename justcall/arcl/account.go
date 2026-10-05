package arcl

import (
	"crypto/des"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"unicode/utf8"
)

// Rindt stores the SIP credential as 3DES-ECB ciphertext in its account export.
// The key matches the first 24 bytes of Rindt's codec material.
const sipPasswordKey = "AE6Jy6OrfB7ZkZg6WD/rQIZf"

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

func (a Account) SIPCredential() (string, error) {
	if a.SIPPassword != "" {
		return a.SIPPassword, nil
	}
	if a.SIPPasswordEnc == "" {
		return "", fmt.Errorf("SIP credential missing from account export")
	}
	ciphertext, err := base64.StdEncoding.DecodeString(a.SIPPasswordEnc)
	if err != nil || len(ciphertext) == 0 || len(ciphertext)%des.BlockSize != 0 {
		return "", fmt.Errorf("invalid encrypted SIP credential in account export")
	}
	block, err := des.NewTripleDESCipher([]byte(sipPasswordKey))
	if err != nil {
		return "", fmt.Errorf("initialize SIP credential decoder: %w", err)
	}
	plaintext := make([]byte, len(ciphertext))
	for offset := 0; offset < len(ciphertext); offset += des.BlockSize {
		block.Decrypt(plaintext[offset:offset+des.BlockSize], ciphertext[offset:offset+des.BlockSize])
	}
	padding := int(plaintext[len(plaintext)-1])
	if padding == 0 || padding > des.BlockSize {
		return "", fmt.Errorf("invalid encrypted SIP credential in account export")
	}
	for _, value := range plaintext[len(plaintext)-padding:] {
		if int(value) != padding {
			return "", fmt.Errorf("invalid encrypted SIP credential in account export")
		}
	}
	credential := string(plaintext[:len(plaintext)-padding])
	if credential == "" || !utf8.ValidString(credential) {
		return "", fmt.Errorf("invalid encrypted SIP credential in account export")
	}
	return credential, nil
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
	seen := make(map[string]bool)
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
		number := account.E164
		if number == "" {
			number = strings.TrimLeft(account.CountryCode, "+") + account.Mobile
		}
		number = "+" + strings.TrimLeft(number, "+")
		if seen[number] {
			return nil, fmt.Errorf("duplicate account number: %s", number)
		}
		seen[number] = true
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
