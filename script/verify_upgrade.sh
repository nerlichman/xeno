#!/bin/bash
# Upgrade verification: install the released xeno 0.0.2 from rubygems.org, build a standalone
# app and a mounted app the 0.0.2 way, and leave sessions in every state a deploy can meet: idle,
# parked on an approval, parked on a question, and parked with a message queued behind it, plus
# a hook on an event name 0.0.2 used. Then upgrade each app to this checkout with the steps in
# docs/upgrading.md, restart it, and resume every session against the fake model.
#
# The released gem and everything the apps install go into an isolated GEM_HOME in the workdir.
# Needs network access to rubygems.org and github.com (the 0.0.2 scaffold pins RubyLLM to git).
#
# Usage: script/verify_upgrade.sh [workdir]
# With XENO_UPGRADE_DATABASE_URL=postgres:///some_scratch_db the mounted app also runs on that
# database, which is dropped and recreated.
set -euo pipefail

export LC_ALL="${LC_ALL:-en_US.UTF-8}"
export RUBYOPT="-Eutf-8"

XENO_PATH="$(cd "$(dirname "$0")/.." && pwd)"
DRIVER="$XENO_PATH/script/verify_upgrade.rb"
WORKDIR="${1:-$(mktemp -d)}"
mkdir -p "$WORKDIR" && WORKDIR="$(cd "$WORKDIR" && pwd)"
PORT=3414
FAKE_PORT=4668
BASE="http://127.0.0.1:$PORT"

export GEM_HOME="$WORKDIR/gems" GEM_PATH="$WORKDIR/gems" PATH="$WORKDIR/gems/bin:$PATH"
unset BUNDLE_PATH BUNDLE_GEMFILE BUNDLE_APP_CONFIG
export FAKE_LLM_PORT="$FAKE_PORT" FAKE_LLM_URL="http://127.0.0.1:$FAKE_PORT"
# Deterministic run: no first-boot registry refresh against real providers.
export XENO_SKIP_MODEL_REFRESH=1

PIDS=()
cleanup() {
  for pid in "${PIDS[@]:-}"; do kill -9 -- "-$pid" "$pid" 2>/dev/null || true; done
}
trap cleanup EXIT

say() { printf "\n\033[1;35m▶ %s\033[0m\n" "$*"; }
fail() { echo "FAIL: $*"; exit 1; }

WAIT_TIMEOUT="${WAIT_TIMEOUT:-120}"
export WAIT_TIMEOUT
wait_until() {
  local what="$1"; shift
  local deadline=$((SECONDS + WAIT_TIMEOUT))
  until "$@"; do
    (( SECONDS < deadline )) || fail "timed out after ${WAIT_TIMEOUT}s waiting for $what"
    sleep 0.3
  done
}
port_free() { ! lsof -ti ":$PORT" >/dev/null 2>&1; }

# A zombie from an aborted run would collide on the ports.
lsof -ti ":$PORT" 2>/dev/null | xargs kill -9 2>/dev/null || true
lsof -ti ":$FAKE_PORT" 2>/dev/null | xargs kill -9 2>/dev/null || true

say "gem install xeno -v 0.0.2 (from rubygems.org, into $GEM_HOME)"
gem install xeno -v 0.0.2 --no-document
gem install webrick --no-document # the fake model's server
gem list --exact xeno

ruby "$DRIVER" fake >"$WORKDIR/fake_llm.log" 2>&1 &
PIDS+=($!)

# The agent both versions run: a fake model, a gated tool that records each charge, and a hook on
# turn.completed, a name 0.0.2 emits and the new version does not.
write_agent() {
  mkdir -p agent/tools agent/hooks
  cat > agent/agent.rb <<'AGENT'
RubyLLM.configure { |c| c.ollama_api_base = ENV.fetch("FAKE_LLM_URL") }

Xeno.agent do
  model "fake-model", provider: :ollama, assume_model_exists: true
end
AGENT
  cat > agent/tools/charge_card.rb <<'TOOL'
class Xeno::Tools::ChargeCard < Xeno::Tool
  description "Charge the customer's card. Irreversible."
  parameter :amount_cents, type: :integer, description: "Amount in cents"
  approval :always

  def execute(amount_cents:)
    File.open(ENV.fetch("CHARGE_LOG"), "a") { |f| f.puts("charged #{amount_cents}") }
    { status: "succeeded", charge_id: "ch_#{amount_cents}" }
  end
end
TOOL
  cat > agent/hooks/turns.rb <<'HOOK'
Xeno.hook "turn.completed" do |event|
  File.open(ENV.fetch("HOOK_LOG"), "a") { |f| f.puts("turn.completed #{event.data['turn_id']}") }
end
HOOK
}

start_server() {
  wait_until "port $PORT to free" port_free
  if [ "$KIND" = standalone ]; then
    PORT=$PORT setsid bundle exec xeno server >>"$APP/server.log" 2>&1 &
  else
    setsid bin/rails server -p "$PORT" -b 127.0.0.1 >>"$APP/server.log" 2>&1 &
  fi
  SERVER=$!
  PIDS+=($SERVER)
  wait_until "the server to boot" curl -sf -o /dev/null "$BASE/agent/v1/health"
}

# A graceful stop, the way a deploy stops workers once their turns have finished.
stop_server() {
  kill -TERM -- "-$SERVER" 2>/dev/null || kill -TERM "$SERVER"
  wait_until "port $PORT to free" port_free
  wait "$SERVER" 2>/dev/null || true
}

drive() { UPGRADE_DATABASE="$DATABASE" bundle exec ruby "$DRIVER" "$1" "$BASE" "$APP/sessions.json"; }

info() { if [ "$KIND" = standalone ]; then bundle exec xeno info; else bin/rails xeno:info; fi; }

build_standalone() {
  say "[$NAME] xeno new (0.0.2), bundle install"
  xeno new "$NAME"
  cd "$APP"
  bundle install --quiet
  DATABASE="$APP/storage/xeno_development.sqlite3"
}

build_mounted() {
  say "[$NAME] rails new, bundle add xeno 0.0.2 with the scaffold's ruby_llm pin, xeno:install, db:migrate"
  rails new "$NAME" --skip-git --skip-bundle --skip-docker --skip-kamal --skip-ci --skip-thruster \
    --skip-solid --skip-test --skip-system-test --skip-javascript --skip-hotwire --skip-jbuilder \
    --skip-brakeman --skip-rubocop --skip-bundler-audit --quiet
  cd "$APP"
  bundle add xeno --version "~> 0.0.2" --skip-install
  # The pin `xeno new` 0.0.2 writes; 0.0.2 does not run on any released ruby_llm.
  cat >> Gemfile <<'GEMS'
gem "ruby_llm", github: "crmne/ruby_llm", ref: "be80b6f1"
GEMS
  if [ -n "$DATABASE_URL_FOR_APP" ]; then
    bundle add pg --skip-install
    export DATABASE_URL="$DATABASE_URL_FOR_APP"
  fi
  bundle install --quiet
  if [ -n "$DATABASE_URL_FOR_APP" ]; then
    DISABLE_DATABASE_ENVIRONMENT_CHECK=1 bin/rails db:drop db:create
    DATABASE="$DATABASE_URL_FOR_APP"
  else
    DATABASE="$APP/storage/development.sqlite3"
  fi
  bin/rails g xeno:install
  bin/rails db:migrate
}

# Steps 2 and 3 of docs/upgrading.md (step 1, the drain, is the graceful stop before it). xeno
# comes from this checkout instead of a version pin.
upgrade() {
  say "[$NAME] upgrade to this checkout: the Gemfile without the ruby_llm pin, bundle update, migrations"
  ruby -e '
    gemfile = File.read("Gemfile")
    gemfile = gemfile.sub(/^gem "xeno".*$/) { %(gem "xeno", path: "#{ARGV[0]}") }
    gemfile = gemfile.gsub(/^# RubyLLM v2 is unreleased.*\n(^#.*\n)*/, "").gsub(/^gem "ruby_llm".*\n/, "")
    File.write("Gemfile", gemfile)
  ' "$XENO_PATH"
  if grep -q "ruby_llm" Gemfile; then fail "the Gemfile still names ruby_llm"; fi
  if [ -f AGENTS.md ]; then sed -i '/Do not unpin, bump, or remove the `ruby_llm` git ref/d' AGENTS.md; fi
  bundle update xeno ruby_llm --quiet
  bundle exec ruby -e 'xeno, llm = Gem.loaded_specs.values_at("xeno", "ruby_llm"); puts "xeno from #{xeno.full_gem_path}, ruby_llm #{llm.version}"'
  if [ "$KIND" = mounted ]; then
    bin/rails xeno:install:migrations
    bin/rails active_storage:install
    bin/rails db:migrate
  fi
}

verify() {
  KIND=$1 NAME=$2 DATABASE_URL_FOR_APP=${3:-}
  APP="$WORKDIR/$NAME"
  rm -rf "$APP"
  cd "$WORKDIR"
  export CHARGE_LOG="$APP/charges.log" HOOK_LOG="$APP/hooks.log"
  unset DATABASE_URL
  "build_$KIND"
  write_agent

  say "[$NAME] 0.0.2: leave sessions idle, parked on an approval, on a question, and with a queued message"
  start_server
  drive before
  stop_server

  upgrade

  say "[$NAME] restart on the new version and resume every session"
  : > "$APP/server.log"
  start_server
  drive after
  stop_server

  # Step 4 of the guide, left for after the restart so the run shows what a missed hook gets.
  say "[$NAME] the hook still on turn.completed is flagged; rename it"
  logs=("$APP/server.log"); [ -d "$APP/log" ] && logs+=("$APP"/log/*.log)
  grep -q '"turn.completed" is not in the event vocabulary' "${logs[@]}" ||
    fail "no warning for the hook on turn.completed"
  echo "ok: the agent logged a warning for the hook on turn.completed"
  [ "$(grep -c . "$HOOK_LOG")" = 1 ] || fail "the hook on turn.completed fired after the upgrade: $(cat "$HOOK_LOG")"
  info > "$APP/info.log"
  grep "turn.completed" "$APP/info.log" || fail "xeno info did not flag the hook on turn.completed"
  sed -i 's/Xeno.hook "turn.completed"/Xeno.hook "turn.settled"/' agent/hooks/turns.rb
  info > "$APP/info.log"
  if grep -q "not in the event vocabulary" "$APP/info.log"; then fail "xeno info still flags a hook after the rename"; fi
  echo "ok: renamed to turn.settled, xeno info is clean"
  if grep -q "image_processing" "$APP/server.log"; then fail "the app asks for the image_processing gem at boot"; fi

  [ "$(sort "$CHARGE_LOG" | tr '\n' ' ')" = "charged 4200 charged 700 " ] ||
    fail "each approved charge runs once: $(cat "$CHARGE_LOG")"
  echo "ok: charges: $(sort "$CHARGE_LOG" | tr '\n' ' ')"
  say "[$NAME] UPGRADE PASS"
}

verify standalone standalone_agent
verify mounted mounted_app
if [ -n "${XENO_UPGRADE_DATABASE_URL:-}" ]; then
  verify mounted mounted_app_pg "$XENO_UPGRADE_DATABASE_URL"
fi

say "UPGRADE VERIFICATION PASS (workdir: $WORKDIR)"
