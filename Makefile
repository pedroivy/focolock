.PHONY: build test install mac adulto

build:
	go build -o focolock ./cmd/focolock

test:
	go test -race ./...

# Binário universal (Intel + Apple Silicon). Rodar num Mac.
mac:
	GOOS=darwin GOARCH=arm64 go build -o dist/focolock-arm64 ./cmd/focolock
	GOOS=darwin GOARCH=amd64 go build -o dist/focolock-amd64 ./cmd/focolock
	lipo -create -output dist/focolock dist/focolock-arm64 dist/focolock-amd64

install: build
	sudo ./focolock instalar

# Atualiza a lista embutida de sites de conteúdo adulto (StevenBlack/hosts,
# extensão porn, licença MIT). Depois: make test e fazer commit do .gz.
ADULT_URL = https://raw.githubusercontent.com/StevenBlack/hosts/master/alternates/porn-only/hosts
adulto:
	curl -fsSL $(ADULT_URL) \
	| awk '$$1=="0.0.0.0" || $$1=="127.0.0.1" { for (i = 2; i <= NF; i++) { if ($$i ~ /^#/) break; print tolower($$i) } }' \
	| grep -E '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$$' \
	| grep -vxE '0\.0\.0\.0|localhost|localhost\.localdomain|broadcasthost' \
	| LC_ALL=C sort -u | gzip -9n > internal/sites/adult_domains.txt.gz
	@echo "$$(gzip -dc internal/sites/adult_domains.txt.gz | wc -l) domínios"
