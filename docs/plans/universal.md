Weird idea not work implementing now:

We use the multiple platform launcher binaries and combine them into a single #!/bin/sh script. The script itself holds the payload entries, each with an attribute describing their target architecture.

When we push the universal script to a machine, the script determines the correct binary to load and the binary reads the entries from its source script's trailer.

This has the consequence of at least doubling any payload that is multi-architecture. I don't have a use case where I want to blindly bind multiple architectures into a single file that would be no less than 35MB.