#!/bin/sh
# [TAG=name] tools/shots.sh [COLUMNS] - contact sheet of build/shots$TAG as build/sheet$TAG.png
cd "$(dirname "$0")/../build" || exit 1
magick montage shots$TAG/*.ppm -tile "${1:-4}x" -geometry ${G:-400x320}+2+2 -background '#444' sheet$TAG.png && ls shots$TAG | wc -l
