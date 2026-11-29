# The menu bar app is built with ~/Projects/CameraBar/build.sh. This Makefile builds the small C tools.
CFLAGS ?= -O2 -Wall
LIBUSB_CFLAGS := $(shell pkg-config --cflags libusb-1.0)
LIBUSB_LIBS   := $(shell pkg-config --libs libusb-1.0)

all: dvc100

dvc100: dvc100.c
	$(CC) $(CFLAGS) $(LIBUSB_CFLAGS) $< $(LIBUSB_LIBS) -lpthread -o $@

lsdesc: lsdesc.c
	$(CC) $(CFLAGS) $(LIBUSB_CFLAGS) $< $(LIBUSB_LIBS) -o $@

clean:
	rm -f dvc100 lsdesc
