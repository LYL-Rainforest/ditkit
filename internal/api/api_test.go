package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/LYL-Rainforest/ditkit/internal/smart"
)

// 用户点「重新连接并刷新」时必须绕过 30 秒缓存，否则刚插拔的设备不会出现在列表里。
func TestForceDisksRefreshesScanCache(t *testing.T) {
	var scanCalls int
	runner := func(_ context.Context, name string, _ ...string) ([]byte, error) {
		if name == "diskutil" {
			return []byte(""), nil // 没有外置盘
		}
		scanCalls++
		return []byte(`{"devices":[]}`), nil
	}
	s := &Server{
		Client:  smart.Client{Binary: "smartctl", Runner: runner},
		Token:   "t",
		Started: time.Now(),
	}
	h := s.Handler()
	call := func(url string) {
		t.Helper()
		req := httptest.NewRequest("GET", url, nil)
		req.Header.Set("Authorization", "Bearer t")
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: got %d, body %s", url, rec.Code, rec.Body.String())
		}
	}

	call("/api/v1/disks")
	if scanCalls != 1 {
		t.Fatalf("首次请求应扫描一次，got %d", scanCalls)
	}
	call("/api/v1/disks")
	if scanCalls != 1 {
		t.Fatalf("TTL 内应复用缓存，got %d", scanCalls)
	}
	call("/api/v1/disks?force=1")
	if scanCalls != 2 {
		t.Fatalf("force 必须重新扫描，got %d", scanCalls)
	}
	call("/api/v1/disks")
	if scanCalls != 2 {
		t.Fatalf("force 后应写入新缓存，got %d", scanCalls)
	}
}

// 鉴权必须只接受完全一致的 Bearer 令牌；错误或缺失令牌一律 401。
func TestAuthRejectsWrongToken(t *testing.T) {
	s := &Server{Token: "s3cr3t-token", Started: time.Now()}
	var reached bool
	h := s.auth(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reached = true
		w.WriteHeader(http.StatusOK)
	}))

	cases := []struct {
		name   string
		header string
		want   int
	}{
		{"correct", "Bearer s3cr3t-token", http.StatusOK},
		{"wrong", "Bearer wrong-token", http.StatusUnauthorized},
		{"missing", "", http.StatusUnauthorized},
		{"wrong scheme", "Basic s3cr3t-token", http.StatusUnauthorized},
		{"prefix only", "Bearer s3cr3t-toke", http.StatusUnauthorized},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			reached = false
			req := httptest.NewRequest("GET", "/api/v1/health", nil)
			if tc.header != "" {
				req.Header.Set("Authorization", tc.header)
			}
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != tc.want {
				t.Fatalf("%s: got %d, want %d", tc.name, rec.Code, tc.want)
			}
			if tc.want == http.StatusOK && !reached {
				t.Fatal("正确令牌应放行到下游 handler")
			}
			if tc.want == http.StatusUnauthorized && reached {
				t.Fatal("错误令牌不应放行到下游 handler")
			}
		})
	}
}
