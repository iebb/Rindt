package arcl

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	cloudBaseURL   = "https://app3.jegotrip.com.cn/api/"
	cloudSecretKey = "online_jego_app"
	cloudSecretVal = "03F0B33929245A16"
	cloudSignSalt  = "jt97&^%!"
	cloudLeafPin   = "dfd57f56eaa70eda906d8a993f826c5ed10b2471da7f4a73f36ee9b3b42a4f0e"
)

var ErrCloudAuthenticationExpired = errors.New("JegoTrip authentication expired; interactive login is required")

var cloudAPIBaseURL = cloudBaseURL

var cloudHTTPClient = &http.Client{
	Transport: &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		TLSClientConfig: &tls.Config{
			MinVersion:         tls.VersionTLS12,
			InsecureSkipVerify: true, // The endpoint's non-standard leaf is verified by its exact pin below.
			VerifyConnection: func(state tls.ConnectionState) error {
				if len(state.PeerCertificates) == 0 {
					return errors.New("cloud server sent no certificate")
				}
				sum := sha256.Sum256(state.PeerCertificates[0].Raw)
				if hex.EncodeToString(sum[:]) != cloudLeafPin {
					return errors.New("cloud server certificate pin mismatch")
				}
				return nil
			},
		},
	},
}

type CallBalance struct {
	Remaining string
	Total     string
}

func GetOutgoingCallBalance(ctx context.Context, account Account) (CallBalance, error) {
	if account.HTTPToken == "" {
		return CallBalance{}, errors.New("account HTTP token is empty")
	}
	payload, err := json.Marshal(struct {
		Type               string `json:"type"`
		FilterFamilyNumber bool   `json:"filterFamilyNumber"`
	}{Type: "1", FilterFamilyNumber: false})
	if err != nil {
		return CallBalance{}, err
	}
	timestamp := time.Now().UnixMilli()
	randomValue, err := rand.Int(rand.Reader, big.NewInt(100))
	if err != nil {
		return CallBalance{}, errors.New("generate call-balance request nonce")
	}
	tsRand := strconv.FormatInt(timestamp, 10) + strconv.FormatInt(randomValue.Int64()+100, 10)
	body, err := encryptCloudBody(payload, tsRand)
	if err != nil {
		return CallBalance{}, errors.New("encrypt call-balance request")
	}
	envelope := struct {
		Sec  string `json:"sec"`
		Body string `json:"body"`
	}{
		Sec:  base64.StdEncoding.EncodeToString([]byte(cloudSecretKey + ";" + tsRand + ";01")),
		Body: base64.StdEncoding.EncodeToString(body),
	}
	requestBody, err := json.Marshal(envelope)
	if err != nil {
		return CallBalance{}, errors.New("encode call-balance request")
	}
	query := url.Values{
		"lang":      {"zh_CN"},
		"token":     {account.HTTPToken},
		"timestamp": {strconv.FormatInt(timestamp, 10)},
		"sign":      {cloudSignature(timestamp)},
	}
	request, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		cloudAPIBaseURL+"service/voip/v1/leftList?"+query.Encode(),
		bytes.NewReader(requestBody),
	)
	if err != nil {
		return CallBalance{}, errors.New("create call-balance request")
	}
	request.Header.Set("Content-Type", "application/json; charset=utf-8")
	response, err := cloudHTTPClient.Do(request)
	if err != nil {
		return CallBalance{}, errors.New("call-balance request failed")
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return CallBalance{}, fmt.Errorf("call-balance request: HTTP %d", response.StatusCode)
	}
	responseData, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if err != nil {
		return CallBalance{}, errors.New("read call-balance response")
	}
	var outer struct {
		Code json.RawMessage `json:"code"`
		Sec  string          `json:"sec"`
		Body string          `json:"body"`
	}
	if err := json.Unmarshal(responseData, &outer); err != nil {
		return CallBalance{}, errors.New("decode call-balance response")
	}
	if code := strings.Trim(string(outer.Code), `"`); code != "0" {
		return CallBalance{}, fmt.Errorf("call-balance request: API code %s", code)
	}
	plain, err := decryptCloudBody(outer.Body, outer.Sec)
	if err != nil {
		return CallBalance{}, errors.New("decrypt call-balance response")
	}
	var result struct {
		Code      json.RawMessage `json:"code"`
		Remaining json.RawMessage `json:"remaining_all"`
		Total     json.RawMessage `json:"total_minutes"`
		Body      struct {
			Remaining json.RawMessage `json:"remaining_all"`
			Total     json.RawMessage `json:"total_minutes"`
		} `json:"body"`
	}
	if err := json.Unmarshal(plain, &result); err != nil {
		return CallBalance{}, errors.New("decode call-balance details")
	}
	if code := strings.Trim(string(result.Code), `"`); code != "" && code != "0" {
		return CallBalance{}, fmt.Errorf("call-balance details: API code %s", code)
	}
	remaining := rawJSONText(result.Body.Remaining)
	total := rawJSONText(result.Body.Total)
	if remaining == "" {
		remaining = rawJSONText(result.Remaining)
		total = rawJSONText(result.Total)
	}
	if remaining == "" {
		var root map[string]json.RawMessage
		_ = json.Unmarshal(plain, &root)
		var body map[string]json.RawMessage
		_ = json.Unmarshal(root["body"], &body)
		return CallBalance{}, fmt.Errorf(
			"call-balance response has no remaining minutes (fields=%s body_fields=%s)",
			jsonObjectKeys(root), jsonObjectKeys(body),
		)
	}
	return CallBalance{Remaining: remaining, Total: total}, nil
}

func rawJSONText(value json.RawMessage) string {
	return strings.TrimSpace(strings.Trim(string(value), `"`))
}

func jsonObjectKeys(value map[string]json.RawMessage) string {
	keys := make([]string, 0, len(value))
	for key := range value {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return strings.Join(keys, ",")
}

func RefreshHTTPTokenSession(ctx context.Context, token string) error {
	if token == "" {
		return errors.New("account HTTP token is empty")
	}
	timestamp := time.Now().UnixMilli()
	query := url.Values{
		"lang":      {"zh_CN"},
		"token":     {token},
		"timestamp": {strconv.FormatInt(timestamp, 10)},
		"sign":      {cloudSignature(timestamp)},
	}
	request, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		cloudAPIBaseURL+"service/voip/v1/refreshToken?"+query.Encode(),
		http.NoBody,
	)
	if err != nil {
		return errors.New("create JegoTrip authentication refresh request")
	}
	response, err := cloudHTTPClient.Do(request)
	if err != nil {
		return errors.New("JegoTrip authentication refresh request failed")
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return fmt.Errorf("JegoTrip authentication refresh: HTTP %d", response.StatusCode)
	}
	responseData, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if err != nil {
		return errors.New("read JegoTrip authentication refresh response")
	}
	var result struct {
		Code json.RawMessage `json:"code"`
	}
	if err := json.Unmarshal(responseData, &result); err != nil {
		return errors.New("decode JegoTrip authentication refresh response")
	}
	code := strings.Trim(string(result.Code), `"`)
	if code == "429" {
		return ErrCloudAuthenticationExpired
	}
	if code != "0" {
		return fmt.Errorf("JegoTrip authentication refresh: API code %s", code)
	}
	return nil
}

func RefreshPhoneLoginToken(ctx context.Context, account Account) (string, error) {
	if account.HTTPToken == "" {
		return "", errors.New("account HTTP token is empty")
	}
	accountID := account.E164
	if accountID == "" {
		accountID = "+" + strings.TrimPrefix(account.CountryCode, "+") + account.Mobile
	}
	payload, err := json.Marshal(map[string]string{"accountId": accountID})
	if err != nil {
		return "", err
	}
	timestamp := time.Now().UnixMilli()
	randomValue, err := rand.Int(rand.Reader, big.NewInt(100))
	if err != nil {
		return "", fmt.Errorf("generate cloud request nonce: %w", err)
	}
	tsRand := strconv.FormatInt(timestamp, 10) + strconv.FormatInt(randomValue.Int64()+100, 10)
	body, err := encryptCloudBody(payload, tsRand)
	if err != nil {
		return "", err
	}
	envelope := struct {
		Sec  string `json:"sec"`
		Body string `json:"body"`
	}{
		Sec:  base64.StdEncoding.EncodeToString([]byte(cloudSecretKey + ";" + tsRand + ";01")),
		Body: base64.StdEncoding.EncodeToString(body),
	}
	requestBody, err := json.Marshal(envelope)
	if err != nil {
		return "", err
	}
	query := url.Values{
		"lang":      {"zh_CN"},
		"token":     {account.HTTPToken},
		"timestamp": {strconv.FormatInt(timestamp, 10)},
		"sign":      {cloudSignature(timestamp)},
	}
	request, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		cloudAPIBaseURL+"service/voip/v1/csb/token?"+query.Encode(),
		bytes.NewReader(requestBody),
	)
	if err != nil {
		return "", err
	}
	request.Header.Set("Content-Type", "application/json; charset=utf-8")
	response, err := cloudHTTPClient.Do(request)
	if err != nil {
		var requestError *url.Error
		if errors.As(err, &requestError) {
			err = requestError.Err
		}
		return "", fmt.Errorf("cloud credential refresh: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return "", fmt.Errorf("cloud credential refresh: HTTP %d", response.StatusCode)
	}
	responseData, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if err != nil {
		return "", fmt.Errorf("read cloud credential response: %w", err)
	}
	var result struct {
		Code json.RawMessage `json:"code"`
		Sec  string          `json:"sec"`
		Body string          `json:"body"`
	}
	if err := json.Unmarshal(responseData, &result); err != nil {
		return "", fmt.Errorf("decode cloud credential response: %w", err)
	}
	code := strings.Trim(string(result.Code), `"`)
	if code == "429" {
		return "", fmt.Errorf("cloud credential refresh: %w", ErrCloudAuthenticationExpired)
	}
	if code != "0" {
		return "", fmt.Errorf("cloud credential refresh: API code %s", code)
	}
	plain, err := decryptCloudBody(result.Body, result.Sec)
	if err != nil {
		return "", fmt.Errorf("decrypt cloud credential response: %w", err)
	}
	var credentials struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(plain, &credentials); err != nil {
		return "", fmt.Errorf("decode Router credentials: %w", err)
	}
	if credentials.Token == "" {
		return "", errors.New("cloud credential response is empty")
	}
	return credentials.Token, nil
}

func cloudSignature(timestamp int64) string {
	block := make([]byte, 16)
	copy(block, cloudSignSalt)
	for index := range len(cloudSignSalt) {
		block[index] += byte(index)
	}
	binary.BigEndian.PutUint64(block[8:], uint64(timestamp))
	sum := sha1.Sum(block)
	return hex.EncodeToString(sum[:])
}

func cloudAESKey(tsRand string) []byte {
	sum := md5.Sum([]byte(cloudSecretVal + tsRand))
	encoded := hex.EncodeToString(sum[:])
	return []byte(encoded[8:24])
}

func encryptCloudBody(payload []byte, tsRand string) ([]byte, error) {
	block, err := aes.NewCipher(cloudAESKey(tsRand))
	if err != nil {
		return nil, err
	}
	padding := block.BlockSize() - len(payload)%block.BlockSize()
	padded := append(append([]byte(nil), payload...), bytes.Repeat([]byte{byte(padding)}, padding)...)
	for offset := 0; offset < len(padded); offset += block.BlockSize() {
		block.Encrypt(padded[offset:offset+block.BlockSize()], padded[offset:offset+block.BlockSize()])
	}
	return padded, nil
}

func decryptCloudBody(encodedBody, encodedSec string) ([]byte, error) {
	sec, err := base64.StdEncoding.DecodeString(encodedSec)
	if err != nil {
		return nil, err
	}
	parts := strings.Split(string(sec), ";")
	if len(parts) < 2 || parts[1] == "" {
		return nil, errors.New("invalid cloud response metadata")
	}
	ciphertext, err := base64.StdEncoding.DecodeString(encodedBody)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(cloudAESKey(parts[1]))
	if err != nil {
		return nil, err
	}
	if len(ciphertext) == 0 || len(ciphertext)%block.BlockSize() != 0 {
		return nil, errors.New("invalid cloud response ciphertext length")
	}
	for offset := 0; offset < len(ciphertext); offset += block.BlockSize() {
		block.Decrypt(ciphertext[offset:offset+block.BlockSize()], ciphertext[offset:offset+block.BlockSize()])
	}
	padding := int(ciphertext[len(ciphertext)-1])
	if padding == 0 || padding > block.BlockSize() || padding > len(ciphertext) {
		return nil, errors.New("invalid cloud response padding")
	}
	for _, value := range ciphertext[len(ciphertext)-padding:] {
		if int(value) != padding {
			return nil, errors.New("invalid cloud response padding")
		}
	}
	return ciphertext[:len(ciphertext)-padding], nil
}
