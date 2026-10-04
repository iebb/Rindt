package arcl

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"
)

func TestCloudBodyRoundTrip(t *testing.T) {
	const tsRand = "1788168000000123"
	want := []byte(`{"accountId":"synthetic"}`)
	encrypted, err := encryptCloudBody(want, tsRand)
	if err != nil {
		t.Fatal(err)
	}
	sec := base64.StdEncoding.EncodeToString([]byte(cloudSecretKey + ";" + tsRand + ";01"))
	got, err := decryptCloudBody(base64.StdEncoding.EncodeToString(encrypted), sec)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("decrypted body = %q, want %q", got, want)
	}
}

func TestCloudSignature(t *testing.T) {
	if got, want := cloudSignature(1788168000000), "177b8672aac671629579de90b9f696ad64cc9015"; got != want {
		t.Fatalf("cloud signature = %q, want %q", got, want)
	}
}

func TestRefreshHTTPTokenSession(t *testing.T) {
	for _, code := range []any{"0", 0} {
		t.Run("success_"+strconv.FormatBool(code == 0), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
				if request.Method != http.MethodPost || request.URL.Path != "/api/service/voip/v1/refreshToken" {
					t.Fatalf("unexpected request %s %s", request.Method, request.URL.Path)
				}
				body, err := io.ReadAll(request.Body)
				if err != nil {
					t.Fatal(err)
				}
				if len(body) != 0 {
					t.Fatalf("refresh request body length = %d, want 0", len(body))
				}
				query := request.URL.Query()
				if query.Get("lang") != "zh_CN" || query.Get("token") != "synthetic-token" {
					t.Fatal("refresh query is missing required values")
				}
				timestamp, err := strconv.ParseInt(query.Get("timestamp"), 10, 64)
				if err != nil || query.Get("sign") != cloudSignature(timestamp) {
					t.Fatal("refresh query signature is invalid")
				}
				_ = json.NewEncoder(response).Encode(map[string]any{"code": code})
			}))
			defer server.Close()
			setCloudTestServer(t, server)
			if err := RefreshHTTPTokenSession(context.Background(), "synthetic-token"); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestRefreshHTTPTokenSessionRejectsExpiredTokenWithoutLeakingIt(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(response).Encode(map[string]any{"code": 429})
	}))
	defer server.Close()
	setCloudTestServer(t, server)
	const token = "sensitive-synthetic-token"
	err := RefreshHTTPTokenSession(context.Background(), token)
	if !errors.Is(err, ErrCloudAuthenticationExpired) {
		t.Fatalf("refresh error = %v", err)
	}
	if bytes.Contains([]byte(err.Error()), []byte(token)) {
		t.Fatal("refresh error contains the token")
	}
}

func TestRefreshPhoneLoginTokenWithoutCachedToken(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		if request.Method != http.MethodPost || request.URL.Path != "/api/service/voip/v1/csb/token" {
			t.Errorf("unexpected request %s %s", request.Method, request.URL.Path)
		}
		if request.URL.Query().Get("token") != "synthetic-http-token" {
			t.Error("Router credential request did not use the account HTTP token")
		}
		var envelope struct {
			Sec  string `json:"sec"`
			Body string `json:"body"`
		}
		if err := json.NewDecoder(request.Body).Decode(&envelope); err != nil {
			t.Error(err)
			return
		}
		plain, err := decryptCloudBody(envelope.Body, envelope.Sec)
		if err != nil || string(plain) != `{"accountId":"+8613800000001"}` {
			t.Errorf("credential request has incorrect account ID: %s, %v", plain, err)
			return
		}
		const responseRand = "1788168000000123"
		encrypted, err := encryptCloudBody([]byte(`{"token":"synthetic-router-token"}`), responseRand)
		if err != nil {
			t.Error(err)
			return
		}
		_ = json.NewEncoder(response).Encode(map[string]any{
			"code": "0",
			"sec":  base64.StdEncoding.EncodeToString([]byte(cloudSecretKey + ";" + responseRand + ";01")),
			"body": base64.StdEncoding.EncodeToString(encrypted),
		})
	}))
	defer server.Close()
	setCloudTestServer(t, server)
	account := Account{HTTPToken: "synthetic-http-token", CountryCode: "86", Mobile: "13800000001"}
	token, err := RefreshPhoneLoginToken(context.Background(), account)
	if err != nil || token != "synthetic-router-token" {
		t.Fatalf("initial Router credential = %q, error = %v", token, err)
	}
}

func TestRefreshPhoneLoginTokenClassifiesOnlyExplicitAuthenticationExpiry(t *testing.T) {
	for _, test := range []struct {
		name    string
		status  int
		code    any
		expired bool
	}{
		{"expired_number", http.StatusOK, 429, true},
		{"expired_string", http.StatusOK, "429", true},
		{"other_api_code", http.StatusOK, 393216, false},
		{"http_rate_limit", http.StatusTooManyRequests, 429, false},
		{"http_failure", http.StatusBadGateway, 429, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, _ *http.Request) {
				response.WriteHeader(test.status)
				_ = json.NewEncoder(response).Encode(map[string]any{"code": test.code})
			}))
			defer server.Close()
			setCloudTestServer(t, server)
			const token = "synthetic-private-http-token"
			_, err := RefreshPhoneLoginToken(context.Background(), Account{HTTPToken: token, E164: "+8613800000001"})
			if err == nil || errors.Is(err, ErrCloudAuthenticationExpired) != test.expired {
				t.Fatalf("incorrect expiry classification: %v", err)
			}
			if bytes.Contains([]byte(err.Error()), []byte(token)) {
				t.Fatal("credential failure exposed the HTTP token")
			}
		})
	}
}

func TestGetOutgoingCallBalance(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		if request.URL.Path != "/api/service/voip/v1/leftList" {
			t.Fatalf("balance path = %s", request.URL.Path)
		}
		var envelope struct {
			Sec  string `json:"sec"`
			Body string `json:"body"`
		}
		if err := json.NewDecoder(request.Body).Decode(&envelope); err != nil {
			t.Fatal(err)
		}
		plain, err := decryptCloudBody(envelope.Body, envelope.Sec)
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(plain, []byte(`{"type":"1","filterFamilyNumber":false}`)) {
			t.Fatalf("balance request = %s", plain)
		}
		const responseRand = "1788168000000123"
		responsePlain := []byte(`{"remaining_all":"42","total_minutes":100}`)
		encrypted, err := encryptCloudBody(responsePlain, responseRand)
		if err != nil {
			t.Fatal(err)
		}
		_ = json.NewEncoder(response).Encode(map[string]any{
			"code": "0",
			"sec":  base64.StdEncoding.EncodeToString([]byte(cloudSecretKey + ";" + responseRand + ";01")),
			"body": base64.StdEncoding.EncodeToString(encrypted),
		})
	}))
	defer server.Close()
	setCloudTestServer(t, server)
	balance, err := GetOutgoingCallBalance(context.Background(), Account{HTTPToken: "synthetic-token"})
	if err != nil {
		t.Fatal(err)
	}
	if balance.Remaining != "42" || balance.Total != "100" {
		t.Fatalf("balance = %+v", balance)
	}
}

func setCloudTestServer(t *testing.T, server *httptest.Server) {
	t.Helper()
	originalURL := cloudAPIBaseURL
	originalClient := cloudHTTPClient
	cloudAPIBaseURL = server.URL + "/api/"
	cloudHTTPClient = server.Client()
	t.Cleanup(func() {
		cloudAPIBaseURL = originalURL
		cloudHTTPClient = originalClient
	})
}
