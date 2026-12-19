#!/bin/bash
# Prepares the review-ladder GitHub App identity (dotfiles-linux-dev#1305).
# The private key is never read, printed or stored in git: it is generated per
# machine from the App settings page and only moved into place.

LADDER_APP_ID=5187697
LADDER_APP_SLUG="guilhermegor-review-ladder"
LADDER_APP_URL="https://github.com/settings/apps/$LADDER_APP_SLUG"

setup_ladder_identity() {
    print_status "section" "PREPARING REVIEW-LADDER IDENTITY"

    local dir="$HOME/.config/ladder"
    local json="$dir/app.json" pem="$dir/app.pem" dl

    mkdir -p "$dir" && chmod 700 "$dir"

    if [ ! -f "$json" ]; then
        printf '{"app_id": %s, "slug": "%s", "pem": "~/.config/ladder/app.pem"}\n' \
            "$LADDER_APP_ID" "$LADDER_APP_SLUG" > "$json"
        print_status "success" "Wrote $json"
    fi

    if [ ! -f "$pem" ]; then
        dl=$(compgen -G "$HOME/Downloads/$LADDER_APP_SLUG.*.pem" | sort | tail -n1 || true)
        if [ -n "$dl" ]; then
            mv "$dl" "$pem" && chmod 600 "$pem"
            print_status "success" "Moved the downloaded key into $pem"
        fi
    fi

    if [ ! -f "$pem" ]; then
        print_status "warning" "OWNER ACTION NEEDED: the ladder private key is missing."
        print_status "info" "1. Open $LADDER_APP_URL"
        print_status "info" "2. Click 'Generate a private key' (downloads a .pem to ~/Downloads)"
        print_status "info" "3. Re-run: make ai_clients (step ladder_identity)"
        return 1
    fi

    chmod 600 "$pem"
    print_status "success" "Review-ladder identity ready ($dir)"
}
