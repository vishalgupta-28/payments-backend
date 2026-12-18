package auth

// Real OAuth sign-in with Google and GitHub. Users sign up / log in with
// their personal provider account; we create or link a local user and issue
// the same JWT + rotating refresh token pair as password login.

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

type oauthProvider struct {
	name        string
	clientID    string
	secret      string
	authURL     string
	tokenURL    string
	userURL     string
	scope       string
}

func providers() map[string]oauthProvider {
	return map[string]oauthProvider{
		"google": {
			name: "google", clientID: os.Getenv("GOOGLE_CLIENT_ID"), secret: os.Getenv("GOOGLE_CLIENT_SECRET"),
			authURL: "https://accounts.google.com/o/oauth2/v2/auth", tokenURL: "https://oauth2.googleapis.com/token",
			userURL: "https://openidconnect.googleapis.com/v1/userinfo", scope: "openid email profile",
		},
		"github": {
			name: "github", clientID: os.Getenv("GITHUB_CLIENT_ID"), secret: os.Getenv("GITHUB_CLIENT_SECRET"),
			authURL: "https://github.com/login/oauth/authorize", tokenURL: "https://github.com/login/oauth/access_token",
			userURL: "https://api.github.com/user", scope: "read:user user:email",
		},
	}
}

func publicBase() string {
	if v := os.Getenv("PUBLIC_BASE_URL"); v != "" {
		return strings.TrimRight(v, "/")
	}
	return "https://payments-backend-5jg0.onrender.com"
}

func frontendURL() string {
	if v := os.Getenv("FRONTEND_URL"); v != "" {
		return strings.TrimRight(v, "/")
	}
	return "https://payflow-frontend-nine.vercel.app"
}

// RegisterOAuth adds Google/GitHub sign-in routes.
func (h *Handler) RegisterOAuth(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/auth/google", h.oauthStart("google"))
	mux.HandleFunc("GET /v1/auth/google/callback", h.oauthCallback("google"))
	mux.HandleFunc("GET /v1/auth/github", h.oauthStart("github"))
	mux.HandleFunc("GET /v1/auth/github/callback", h.oauthCallback("github"))
}

func (h *Handler) oauthStart(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		p := providers()[name]
		if p.clientID == "" || p.secret == "" {
			http.Redirect(w, r, frontendURL()+"#auth_error="+name+"_not_configured", http.StatusFound)
			return
		}
		b := make([]byte, 16)
		rand.Read(b)
		state := hex.EncodeToString(b)
		http.SetCookie(w, &http.Cookie{Name: "oauth_state", Value: state, Path: "/v1/auth/", MaxAge: 600, HttpOnly: true, Secure: true, SameSite: http.SameSiteLaxMode})
		q := url.Values{
			"client_id": {p.clientID}, "redirect_uri": {publicBase() + "/v1/auth/" + name + "/callback"},
			"response_type": {"code"}, "scope": {p.scope}, "state": {state},
		}
		http.Redirect(w, r, p.authURL+"?"+q.Encode(), http.StatusFound)
	}
}

func (h *Handler) oauthCallback(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		fail := func(reason string) {
			http.Redirect(w, r, frontendURL()+"#auth_error="+reason, http.StatusFound)
		}
		cookie, err := r.Cookie("oauth_state")
		if err != nil || cookie.Value == "" || cookie.Value != r.URL.Query().Get("state") {
			fail("invalid_state")
			return
		}
		code := r.URL.Query().Get("code")
		if code == "" {
			fail("missing_code")
			return
		}
		p := providers()[name]
		access, err := exchangeCode(r.Context(), p, code)
		if err != nil {
			slog.ErrorContext(r.Context(), "oauth exchange failed", "provider", name, "err", err)
			fail("token_exchange_failed")
			return
		}
		providerID, email, displayName, err := fetchProviderUser(r.Context(), p, access)
		if err != nil || email == "" {
			fail("no_email_from_provider")
			return
		}
		tokens, err := h.svc.OAuthLogin(r.Context(), name, providerID, email, displayName)
		if err != nil {
			slog.ErrorContext(r.Context(), "oauth login failed", "provider", name, "err", err)
			fail("login_failed")
			return
		}
		frag := url.Values{"access_token": {tokens.Access}, "refresh_token": {tokens.Refresh}, "provider": {name}}
		http.Redirect(w, r, frontendURL()+"/#"+frag.Encode(), http.StatusFound)
	}
}

func exchangeCode(ctx context.Context, p oauthProvider, code string) (string, error) {
	form := url.Values{
		"client_id": {p.clientID}, "client_secret": {p.secret}, "code": {code},
		"redirect_uri": {publicBase() + "/v1/auth/" + p.name + "/callback"}, "grant_type": {"authorization_code"},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, p.tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var out struct {
		AccessToken string `json:"access_token"`
	}
	if err := json.Unmarshal(body, &out); err != nil || out.AccessToken == "" {
		return "", fmt.Errorf("no access token from %s", p.name)
	}
	return out.AccessToken, nil
}

func fetchProviderUser(ctx context.Context, p oauthProvider, access string) (string, string, string, error) {
	get := func(u string) ([]byte, error) {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("Authorization", "Bearer "+access)
		req.Header.Set("Accept", "application/json")
		resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		return io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	}
	body, err := get(p.userURL)
	if err != nil {
		return "", "", "", err
	}
	if p.name == "google" {
		var u struct {
			Sub   string `json:"sub"`
			Email string `json:"email"`
			Name  string `json:"name"`
		}
		if err := json.Unmarshal(body, &u); err != nil {
			return "", "", "", err
		}
		return u.Sub, u.Email, u.Name, nil
	}
	var u struct {
		ID    int64  `json:"id"`
		Email string `json:"email"`
		Name  string `json:"name"`
		Login string `json:"login"`
	}
	if err := json.Unmarshal(body, &u); err != nil {
		return "", "", "", err
	}
	email := u.Email
	if email == "" {
		eb, err := get("https://api.github.com/user/emails")
		if err == nil {
			var emails []struct {
				Email    string `json:"email"`
				Primary  bool   `json:"primary"`
				Verified bool   `json:"verified"`
			}
			json.Unmarshal(eb, &emails)
			for _, e := range emails {
				if e.Primary && e.Verified {
					email = e.Email
					break
				}
			}
			if email == "" && len(emails) > 0 {
				email = emails[0].Email
			}
		}
	}
	name := u.Name; if name == "" { name = u.Login }; return fmt.Sprint(u.ID), email, name, nil
}

// OAuthLogin finds or creates the local user for a provider identity and
// issues a token pair.
func (s *Service) OAuthLogin(ctx context.Context, provider, providerUserID, email, displayName string) (Tokens, error) {
	email = strings.TrimSpace(strings.ToLower(email))
	var userID uuid.UUID
	err := s.pool.QueryRow(ctx,
		`SELECT user_id FROM oauth_identities WHERE provider=$1 AND provider_user_id=$2`,
		provider, providerUserID).Scan(&userID)
	if errors.Is(err, pgx.ErrNoRows) {
		// Link to an existing account with the same email, else create one.
		err = s.pool.QueryRow(ctx, `SELECT id FROM users WHERE email=$1`, email).Scan(&userID)
		if errors.Is(err, pgx.ErrNoRows) {
			err = s.pool.QueryRow(ctx,
				`INSERT INTO users (email, password_hash) VALUES ($1, 'oauth-no-password') RETURNING id`, email).Scan(&userID)
			if err != nil {
				return Tokens{}, fmt.Errorf("create oauth user: %w", err)
			}
		} else if err != nil {
			return Tokens{}, err
		}
		if _, err := s.pool.Exec(ctx,
			`INSERT INTO oauth_identities (provider, provider_user_id, user_id, email, display_name) VALUES ($1,$2,$3,$4,$5)
			 ON CONFLICT (provider, provider_user_id) DO UPDATE SET display_name=EXCLUDED.display_name`,
			provider, providerUserID, userID, email, displayName); err != nil {
			return Tokens{}, fmt.Errorf("link oauth identity: %w", err)
		}
	} else if err != nil {
		return Tokens{}, err
	}
	s.pool.Exec(ctx, `UPDATE oauth_identities SET display_name=$3 WHERE provider=$1 AND provider_user_id=$2 AND $3<>''`, provider, providerUserID, displayName)
	s.pool.Exec(ctx, `UPDATE users SET password_hash='oauth-no-password' WHERE id=$1 AND password_hash IS NULL`, userID)
	return s.issue(ctx, s.q, userID, uuid.New(), nil)
}
