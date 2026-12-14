"""
kipro_app.py - one window, two tabs:
    Ki Pro Ultra (DVR)   -> akpi_gui.App   (uses akpi.py)
    Ki Pro Rack (DVRA)   -> kiprorack_gui.App (standalone, no akpi.py)

The two tabs share nothing but the window: separate engines, tables and actions,
so a problem in one can't touch the other. Both still run alone
(python akpi_gui.py / python kiprorack_gui.py).

Run:  python kipro_app.py
Needs akpi.py, akpi_gui.py, kiprorack_gui.py, DVR.txt in the same folder.
"""
import tkinter as tk
from tkinter import ttk

import akpi_gui
import kiprorack_gui


def main():
    kiprorack_gui.ECHO_STDOUT = False      # Ultra's console tab captures stdout; keep Rack lines in the Rack console
    root = tk.Tk()
    root.title("AJA Ki Pro Utility")
    root.geometry("1200x700")
    tabs = ttk.Notebook(root)
    tabs.pack(fill="both", expand=True)
    tabs.add(akpi_gui.App(tabs), text="  Ki Pro Ultra (DVR)  ")
    tabs.add(kiprorack_gui.App(tabs), text="  Ki Pro Rack (DVRA)  ")
    root.mainloop()


if __name__ == "__main__":
    main()
