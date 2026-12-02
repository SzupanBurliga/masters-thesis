.PHONY: monitoring monitoring-down up down test fmt build seed proto gql certs tokens psql

COMPOSE = docker compose -f infra/docker-compose.yml
# ważność tokenów JWT (cmd/tokens ma domyślnie 24h, a run_experiment.sh wymaga >= 48h zapasu)
TOKENS_TTL ?= 2160h
# liczba tokenów legalnych: rate limit (C4/C5) liczony jest na token; A2 do 0,7*12000 = 8400 req/s -> 21 req/s na token
TOKENS_N ?= 400

up:
	$(COMPOSE) up -d postgres

down:
	$(COMPOSE) --profile rest --profile graphql --profile grpc down -v

build:
	$(COMPOSE) --profile rest --profile graphql --profile grpc build

seed:
	cd app && go run ./cmd/seed

# Go (testy zgodności equiv wymagają bazy: make up, bez niej są pomijane) + testy skryptów powłoki
test:
	cd app && go test ./...
	loadtests/tests/run.sh

proto:
	cd app && protoc --proto_path=api --go_out=. --go_opt=module=thesis/app --go-grpc_out=. --go-grpc_opt=module=thesis/app api/service.proto

gql:
	cd app && go run github.com/99designs/gqlgen generate

certs:
	infra/certs/gen.sh

tokens:
	cd app && go run ./cmd/tokens -n $(TOKENS_N) -ttl $(TOKENS_TTL) -out ../loadtests/tokens.json

fmt:
	cd app && gofmt -l -w .

psql:
	psql postgres://postgres:test@localhost:5432/shop


# Podgląd na żywo: Grafana http://localhost:3000, Prometheus http://localhost:9090 (opcjonalny, obciąża maszynę)
monitoring:
	$(COMPOSE) --profile monitoring up -d

monitoring-down:
	$(COMPOSE) --profile monitoring stop prometheus grafana
	$(COMPOSE) --profile monitoring rm -f prometheus grafana
