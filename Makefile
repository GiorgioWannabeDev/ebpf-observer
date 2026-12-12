PYTHON ?= python3
INPUT_DIR ?= results
OUTPUT_DIR ?= plots

.PHONY: plot clean help

plot:
	$(PYTHON) plot_results.py -i "$(INPUT_DIR)" -o "$(OUTPUT_DIR)"

clean:
	rm -rf "$(OUTPUT_DIR)"

help:
	@echo "Targets:"
	@echo "  plot   Generate PNG plots from $(INPUT_DIR)/*.json into $(OUTPUT_DIR)/ (default)"
	@echo "  clean  Remove generated $(OUTPUT_DIR)/ directory"
	@echo "  help   Show this help message"
