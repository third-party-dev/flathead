.PHONY: all full test stub busybox
all:; ./build.sh
full:; ./build.sh --full
stub:; stub/build.sh
busybox:; busybox/build.sh

# Shell-variant tests under each shell found, then the ELF-mode tests.
test: all
	-posix/test.sh dash
	-posix/test.sh bash
	-posix/test.sh "busybox sh"
	test/elf.sh

# Deleting build outputs is left for you to enable (and run) yourself:
#.PHONY: clean
clean:
	rm -rf build dist stub/out stub/target busybox/out busybox/cache
