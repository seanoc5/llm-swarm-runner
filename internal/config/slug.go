package config

import "strings"

// ResolveSlug returns the compact display slug for a project. Precedence:
// host override (host.yml projects[].slug) → repo config (.swarm/config.yml slug) → AutoSlug.
// The canonical project id (owner/repo) is never changed by this; slugs are display-only.
func ResolveSlug(repo, hostSlug, repoSlug, defaultOwner string) string {
	if s := strings.TrimSpace(hostSlug); s != "" {
		return s
	}
	if s := strings.TrimSpace(repoSlug); s != "" {
		return s
	}
	return AutoSlug(repo, defaultOwner)
}

// AutoSlug derives a deterministic 3–4 char lowercase slug from "owner/name".
// A configured defaultOwner is stripped when it matches the repo's owner; for any other
// owner the owner tokens are kept so cross-owner repos with the same name stay distinct.
// Tokens split on - _ . and the first four chars budget is shared by token count:
// 1 token → first 4 chars; 2 → 2+2 (oconeco-ui → ocui); 3 → 1+1+2 (publicdocs-harvest-py → phpy);
// 4+ → initials of the first four tokens. Very short names may yield fewer than 3 chars.
func AutoSlug(repo, defaultOwner string) string {
	owner, name := "", repo
	if i := strings.Index(repo, "/"); i >= 0 {
		owner, name = repo[:i], repo[i+1:]
	}
	text := name
	if owner != "" && defaultOwner != "" && !strings.EqualFold(owner, defaultOwner) {
		text = owner + "-" + name
	}
	tokens := slugTokens(text)
	if len(tokens) == 0 {
		return ""
	}
	var out string
	switch n := len(tokens); {
	case n == 1:
		out = firstN(tokens[0], 4)
	case n == 2:
		out = firstN(tokens[0], 2) + firstN(tokens[1], 2)
	case n == 3:
		out = firstN(tokens[0], 1) + firstN(tokens[1], 1) + firstN(tokens[2], 2)
	default:
		for i := 0; i < n && i < 4; i++ {
			out += firstN(tokens[i], 1)
		}
	}
	return out
}

func slugTokens(s string) []string {
	f := strings.FieldsFunc(strings.ToLower(s), func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9')
	})
	return f
}

func firstN(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n]
}
