.PHONY: all clean
all:
	@sh scripts/build-native.sh

clean:
	@test -n "$(MIX_APP_PATH)"
	$(RM) "$(MIX_APP_PATH)/priv/relatex_nif.so" "$(MIX_APP_PATH)/.relatex-build"
