package arcl

import (
	"bytes"
	"crypto/des"
	"encoding/base64"
	"testing"
)

func TestSIPCredentialSupportsBothExportFormats(t *testing.T) {
	const want = "synthetic-sip-password"
	block, err := des.NewTripleDESCipher([]byte(sipPasswordKey))
	if err != nil {
		t.Fatal(err)
	}
	padding := des.BlockSize - len(want)%des.BlockSize
	plain := append([]byte(want), bytes.Repeat([]byte{byte(padding)}, padding)...)
	ciphertext := make([]byte, len(plain))
	for i := 0; i < len(plain); i += des.BlockSize {
		block.Encrypt(ciphertext[i:i+des.BlockSize], plain[i:i+des.BlockSize])
	}
	for _, account := range []Account{
		{SIPPassword: want},
		{SIPPasswordEnc: base64.StdEncoding.EncodeToString(ciphertext)},
		{SIPPassword: want, SIPPasswordEnc: "invalid-cached-ciphertext"},
	} {
		got, err := account.SIPCredential()
		if err != nil || got != want {
			t.Fatal("account export SIP credential was not decoded correctly")
		}
	}
	for _, invalid := range []string{"", "not-base64", base64.StdEncoding.EncodeToString([]byte{1}), base64.StdEncoding.EncodeToString(make([]byte, 8))} {
		if _, err := (Account{SIPPasswordEnc: invalid}).SIPCredential(); err == nil {
			t.Fatal("invalid encrypted credential was accepted")
		}
	}
}
