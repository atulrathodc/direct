.PHONY: build app run restart clean

build:
	swift build

app:
	chmod +x scripts/build_app.sh
	./scripts/build_app.sh

run: app
	open build/Direct.app

restart: app
	-pkill -x Direct 2>/dev/null || true
	sleep 0.4
	open -n build/Direct.app

clean:
	rm -rf .build build
