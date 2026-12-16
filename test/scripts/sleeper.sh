#!/bin/sh
trap "echo got TERM; exit 143" TERM
sleep 30 &
wait
