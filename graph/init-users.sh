#!/bin/sh
# Give each Luna app that keeps a graph its own Neo4j user on the shared graph (luna-sentia-graph), and keep its
# password in sync with LUNA<APP>_GRAPH_PASSWORD; safe to run on every start.
# Neo4j Community has one database and no roles: every user can read and write all of it, so each app keeps to
# its own nodes (Lexia puts the person's id on every node and names it in every query).
# LUNA<APP>_GRAPH_PASSWORD must equal GRAPH_PASSWORD in that app's .env.
set -eu

admin() {
    cypher-shell -a "$GRAPH_URL" -u neo4j -p "$NEO4J_PASSWORD" -d system "$@"
}

for app in lexia; do
    name="luna$app"
    password=$(printenv "$(echo "LUNA${app}_GRAPH_PASSWORD" | tr '[:lower:]' '[:upper:]')" || true)
    if [ -z "$password" ]; then
        echo "Skipping $name: no password set"
        continue
    fi
    case $password in *"'"* | *'\'*)
        echo "Skipping $name: its password may not contain ' or \\" >&2
        continue ;;
    esac
    # Signing in with it already works: nothing to change (Neo4j refuses to set a password to itself).
    if cypher-shell -a "$GRAPH_URL" -u "$name" -p "$password" "RETURN 1" >/dev/null 2>&1; then
        echo "Ready: $name"
        continue
    fi
    if admin --param "name => '$name'" "SHOW USERS YIELD user WHERE user = \$name RETURN user" | grep -q "$name"; then
        admin --param "name => '$name'" --param "password => '$password'" \
            "ALTER USER \$name SET PLAINTEXT PASSWORD \$password CHANGE NOT REQUIRED"
    else
        admin --param "name => '$name'" --param "password => '$password'" \
            "CREATE USER \$name SET PLAINTEXT PASSWORD \$password CHANGE NOT REQUIRED"
    fi
    echo "Ready: $name"
done
