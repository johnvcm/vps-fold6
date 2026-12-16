#!/usr/bin/env python3
"""Compatibility wrapper for the old script name.

The panel collector is now bin/vps-panel.py; this wrapper keeps scripts,
bookmarks and older docs that call vps-tela.py working.
"""
import os
import pathlib
import sys

target = pathlib.Path(__file__).resolve().with_name("vps-panel.py")
os.execv(sys.executable, [sys.executable, str(target), *sys.argv[1:]])
