TARGETS = pass_sand.glsl pass_final.glsl pass_debug.glsl project_vel.glsl diffuse_vel.glsl diffuse_pressure.glsl advect.glsl
.PHONY: all clean build
build: $(TARGETS)
	echo "built passes"
# This Makefile generates GLSL shader files from their template files.
%.glsl: %.glsl.in
	@echo "Generating $@ from $<"
	cat material.glsl.header $< > $@
clean:
	@echo "Cleaning up generated files"
	rm -f $(TARGETS)
all: build
	@echo "All shader files are up to date."
