"""
kipro_clipnames.py - reads clip names for the Ki Pro apps from either:
  * the launch Recording Schedule (.xlsx): finds every cell that is exactly a
    DVR label (DVR-12, DVRA-3, DVRHLS-2) and takes the clip name from the cell
    right next to it - the same rule dvr_inventory_tool.py uses; or
  * an IP,CLIP_NAME CSV (header row optional, column order doesn't matter).
Anything the file doesn't name comes back as SPARE, like the inventory tool.
Excel needs openpyxl.
"""
import csv
import re

try:
    import openpyxl
except ImportError:
    openpyxl = None

IP_RE = re.compile(r'^\d{1,3}(\.\d{1,3}){3}$')
AUTO_LABEL_RE = re.compile(r'^DVR(A|HLS)?-\d+$', re.IGNORECASE)
EXCEL_EXTS = (".xlsx", ".xlsm")
FILE_TYPES = (("Recording schedule (.xlsx) or clip name CSV", "*.xlsx *.xlsm *.csv"),
              ("Excel files", "*.xlsx *.xlsm"), ("CSV files", "*.csv"), ("All files", "*.*"))


def parse_schedule_xlsx(path):
    """{DVR-N label (upper case): clip name}, first match wins."""
    if openpyxl is None:
        raise RuntimeError("The 'openpyxl' package is required to read Excel files.\n"
                           "Install it with:  pip install openpyxl")
    wb = openpyxl.load_workbook(path, data_only=True)
    label_clip = {}
    for ws in wb.worksheets:
        for row in ws.iter_rows():
            cells = list(row)
            for i, cell in enumerate(cells):
                if not isinstance(cell.value, str):
                    continue
                label = cell.value.strip()
                if not AUTO_LABEL_RE.match(label):
                    continue
                label = label.upper()
                if label in label_clip:
                    continue
                if i + 1 < len(cells):
                    nxt = cells[i + 1].value
                    if nxt is not None and str(nxt).strip() != '':
                        label_clip[label] = str(nxt).strip()
    return label_clip


def parse_ip_clip_csv(path):
    """{ip: clip name}. Whichever of the first two columns looks like an IP is the IP."""
    ip_clip = {}
    with open(path, "r", encoding="utf-8-sig", newline="") as f:
        rows = [r for r in csv.reader(f) if any(c.strip() for c in r)]
    for row in rows:
        if len(row) < 2:
            continue
        a, b = row[0].strip(), row[1].strip()
        if IP_RE.match(a):
            ip, clip = a, b
        elif IP_RE.match(b):
            ip, clip = b, a
        else:
            continue
        if clip:
            ip_clip[ip] = clip
    return ip_clip


def is_excel(path):
    return path.lower().endswith(EXCEL_EXTS)


def clip_names_for(path, entries):
    """entries: [(ip, label_or_None)] = the devices this tab handles.
    Returns ({ip: clip name or 'SPARE'}, matched_count)."""
    if is_excel(path):
        label_clip = parse_schedule_xlsx(path)
        found = {ip: label_clip[label.upper()] for ip, label in entries
                 if label and label.upper() in label_clip}
    else:
        raw = parse_ip_clip_csv(path)
        found = {ip: raw[ip] for ip, _ in entries if ip in raw}
    return {ip: found.get(ip) or "SPARE" for ip, _ in entries}, len(found)
