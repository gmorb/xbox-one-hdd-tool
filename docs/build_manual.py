#!/usr/bin/env python3
"""Builds docs/Xbox-One-HDD-Tool-Manual.pdf.

Requires: reportlab, and Inter converted to TrueType in docs/fonts (see README in that folder).
Usage: python3 build_manual.py <version> <out.pdf> <icon.png>
"""
import sys
from pathlib import Path

from reportlab.graphics.shapes import Drawing, Rect, String
from reportlab.lib import colors
from reportlab.lib.enums import TA_LEFT
from reportlab.lib.pagesizes import letter
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import inch
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.platypus import (BaseDocTemplate, CondPageBreak, Flowable, Frame, KeepTogether, NextPageTemplate,
                                PageBreak, PageTemplate, Paragraph, Spacer, Table, TableStyle)
from reportlab.platypus.tableofcontents import TableOfContents

VERSION = sys.argv[1] if len(sys.argv) > 1 else "1.5.0"
OUT = sys.argv[2] if len(sys.argv) > 2 else "manual.pdf"
ICON = sys.argv[3] if len(sys.argv) > 3 else None
FONTS = Path(__file__).parent / "fonts"

for name in ["Inter-Light", "Inter-Regular", "Inter-Medium", "Inter-SemiBold", "Inter-Bold",
             "InterDisplay-Light", "InterDisplay-ExtraLight", "InterDisplay-SemiBold"]:
    pdfmetrics.registerFont(TTFont(name, str(FONTS / f"{name}.ttf")))
pdfmetrics.registerFont(TTFont("Mono", str(FONTS / "DejaVuSansMono.ttf")))
pdfmetrics.registerFontFamily("Inter", normal="Inter-Regular", bold="Inter-SemiBold",
                              italic="Inter-Regular", boldItalic="Inter-SemiBold")

# ---- Tokens (match the app) --------------------------------------------------------------
CHARCOAL = colors.HexColor("#1B1D1F")
SLATE = colors.HexColor("#2A2D31")
INK = colors.HexColor("#25282C")
MUTED = colors.HexColor("#6B7178")
RULE = colors.HexColor("#E1E4E7")
GREEN = colors.HexColor("#107C10")
GREEN_HI = colors.HexColor("#3FB337")
TIP_BG = colors.HexColor("#EAF4E9")
WARN_BG = colors.HexColor("#FBF2DE")
WARN = colors.HexColor("#C98A0B")
DANGER_BG = colors.HexColor("#FBE7E8")
DANGER = colors.HexColor("#A4262C")
PART = {"Temp Content": "#7A8088", "User Content": "#107C10", "System Support": "#2D7DD2",
        "System Update": "#D9A21B", "System Update 2": "#C8642A"}

PAGE_W, PAGE_H = letter
MARGIN_X = 0.95 * inch
TOP, BOTTOM = 0.92 * inch, 0.8 * inch

body = ParagraphStyle("body", fontName="Inter-Regular", fontSize=9.6, leading=14.4, textColor=INK, spaceAfter=6)
lead = ParagraphStyle("lead", parent=body, fontName="Inter-Light", fontSize=12, leading=18, textColor=colors.HexColor("#3A3E43"), spaceAfter=10)
h1 = ParagraphStyle("h1", fontName="InterDisplay-Light", fontSize=30, leading=36, textColor=CHARCOAL, spaceAfter=4)
h2 = ParagraphStyle("h2", fontName="InterDisplay-SemiBold", fontSize=14, leading=19, textColor=CHARCOAL, spaceBefore=14, spaceAfter=6)
h3 = ParagraphStyle("h3", fontName="Inter-SemiBold", fontSize=10.5, leading=15, textColor=CHARCOAL, spaceBefore=8, spaceAfter=3)
small = ParagraphStyle("small", parent=body, fontSize=8.5, leading=12.5, textColor=MUTED)
cell = ParagraphStyle("cell", parent=body, fontSize=9, leading=13, spaceAfter=0)
cellb = ParagraphStyle("cellb", parent=cell, fontName="Inter-SemiBold")
mono = ParagraphStyle("mono", parent=cell, fontName="Mono", fontSize=7.6, leading=12, textColor=colors.HexColor("#3A3E43"))
callout_style = ParagraphStyle("callout", parent=body, fontSize=9.2, leading=13.8, spaceAfter=0)
step_style = ParagraphStyle("step", parent=body, spaceAfter=0)
toc1 = ParagraphStyle("toc1", fontName="Inter-Regular", fontSize=11, leading=22, textColor=INK, leftIndent=0)


# ---- Flowables -----------------------------------------------------------------------------
class ChapterTitle(Flowable):
    """Large light title with the app's green pivot underline. Registers a TOC entry."""

    def __init__(self, text):
        super().__init__()
        self.text = text

    def wrap(self, aw, ah):
        self.width = aw
        return aw, 58

    def draw(self):
        c = self.canv
        c.setFont("InterDisplay-Light", 30)
        c.setFillColor(CHARCOAL)
        c.drawString(0, 22, self.text)
        c.setFillColor(GREEN_HI)
        c.rect(0, 8, 56, 3.2, stroke=0, fill=1)


class Callout(Flowable):
    def __init__(self, kind, text, title=None):
        super().__init__()
        bg, bar = {"tip": (TIP_BG, GREEN), "warn": (WARN_BG, WARN), "danger": (DANGER_BG, DANGER)}[kind]
        label = title or {"tip": "Tip", "warn": "Note", "danger": "Warning"}[kind]
        self.bg, self.bar = bg, bar
        self.p = Paragraph(f'<font name="Inter-SemiBold">{label}.</font>  {text}', callout_style)

    def wrap(self, aw, ah):
        self.width = aw
        _, h = self.p.wrap(aw - 34, ah)
        self.height = h + 22
        return aw, self.height + 10

    def draw(self):
        c = self.canv
        c.setFillColor(self.bg)
        c.rect(0, 10, self.width, self.height, stroke=0, fill=1)
        c.setFillColor(self.bar)
        c.rect(0, 10, 3.5, self.height, stroke=0, fill=1)
        self.p.drawOn(c, 18, 21)


class StepNumber(Flowable):
    def __init__(self, n):
        super().__init__()
        self.n = n

    def wrap(self, aw, ah):
        return 20, 20

    def draw(self):
        c = self.canv
        c.setFillColor(GREEN)
        c.rect(0, 0, 18, 18, stroke=0, fill=1)
        c.setFillColor(colors.white)
        c.setFont("Inter-SemiBold", 9)
        c.drawCentredString(9, 5.3, str(self.n))


def steps(items):
    rows = [[StepNumber(i), Paragraph(t, step_style)] for i, t in enumerate(items, 1)]
    t = Table(rows, colWidths=[30, None])
    t.setStyle(TableStyle([("VALIGN", (0, 0), (-1, -1), "TOP"), ("LEFTPADDING", (0, 0), (-1, -1), 0),
                           ("RIGHTPADDING", (0, 0), (-1, -1), 0), ("TOPPADDING", (0, 0), (-1, -1), 0),
                           ("BOTTOMPADDING", (0, 0), (-1, -1), 7), ("TOPPADDING", (1, 0), (1, -1), 1.5)]))
    return [t, Spacer(1, 4)]


def bullets(items):
    rows = [[Paragraph('<font color="#3FB337">■</font>', ParagraphStyle("b", parent=body, fontSize=7, leading=15.5)),
             Paragraph(t, step_style)] for t in items]
    t = Table(rows, colWidths=[16, None])
    t.setStyle(TableStyle([("VALIGN", (0, 0), (-1, -1), "TOP"), ("LEFTPADDING", (0, 0), (-1, -1), 0),
                           ("RIGHTPADDING", (0, 0), (-1, -1), 0), ("TOPPADDING", (0, 0), (-1, -1), 0),
                           ("BOTTOMPADDING", (0, 0), (-1, -1), 6)]))
    return [t, Spacer(1, 4)]


def table(rows, widths, header=True, mono_cols=()):
    data = []
    for r, row in enumerate(rows):
        out = []
        for c, v in enumerate(row):
            if isinstance(v, Flowable):
                out.append(v)
            else:
                st = cellb if (header and r == 0) else (mono if c in mono_cols else cell)
                out.append(Paragraph(str(v), st))
        data.append(out)
    t = Table(data, colWidths=widths, repeatRows=1 if header else 0)
    style = [("VALIGN", (0, 0), (-1, -1), "TOP"), ("LINEBELOW", (0, 0), (-1, -1), 0.5, RULE),
             ("TOPPADDING", (0, 0), (-1, -1), 4.5), ("BOTTOMPADDING", (0, 0), (-1, -1), 4.5),
             ("LEFTPADDING", (0, 0), (-1, -1), 6), ("RIGHTPADDING", (0, 0), (-1, -1), 6)]
    if header:
        style += [("LINEBELOW", (0, 0), (-1, 0), 1.2, CHARCOAL)]
    t.setStyle(TableStyle(style))
    return [t, Spacer(1, 10)]


def swatch(hexcolor):
    d = Drawing(10, 10)
    d.add(Rect(0, 0, 10, 10, fillColor=colors.HexColor(hexcolor), strokeColor=None))
    return d


def layout_bar(width, user_mb, label):
    parts = [("Temp Content", 41984), ("User Content", user_mb), ("System Support", 40960),
             ("System Update", 12288), ("System Update 2", 7168)]
    total = sum(max(mb, 18000) for _, mb in parts)
    d = Drawing(width, 34)
    x = 0
    for name, mb in parts:
        w = width * max(mb, 18000) / total
        d.add(Rect(x, 12, w - 2, 16, fillColor=colors.HexColor(PART[name]), strokeColor=None))
        x += w
    d.add(String(0, 0, label, fontName="Inter-Regular", fontSize=8, fillColor=MUTED))
    return d


# ---- Document template ---------------------------------------------------------------------
class ManualDoc(BaseDocTemplate):
    def __init__(self, filename):
        super().__init__(filename, pagesize=letter, leftMargin=MARGIN_X, rightMargin=MARGIN_X,
                         topMargin=TOP, bottomMargin=BOTTOM, title="Xbox One HDD Tool: User manual",
                         author="Xbox One HDD Tool contributors", subject=f"User manual for version {VERSION}",
                         creator="build_manual.py")
        frame = Frame(MARGIN_X, BOTTOM, PAGE_W - 2 * MARGIN_X, PAGE_H - TOP - BOTTOM, id="f", leftPadding=0,
                      rightPadding=0, topPadding=0, bottomPadding=0)
        self.addPageTemplates([PageTemplate("cover", [frame], onPage=draw_cover),
                               PageTemplate("body", [frame], onPageEnd=draw_body)])
        self.chapter = ""

    def beforeDocument(self):
        self.chapter = ""

    def afterFlowable(self, f):
        if isinstance(f, ChapterTitle):
            self.chapter = f.text
            key = f"ch-{f.text}"
            self.canv.bookmarkPage(key)
            self.canv.addOutlineEntry(f.text, key, level=0)
            self.notify("TOCEntry", (0, f.text, self.page - 1, key))


def draw_cover(c, doc):
    c.saveState()
    c.setFillColor(CHARCOAL)
    c.rect(0, 0, PAGE_W, PAGE_H, stroke=0, fill=1)
    # Metro tiles motif, top right
    big, sm, gap = 2.4 * inch, 1.17 * inch, 0.06 * inch
    gx = PAGE_W - MARGIN_X - big - gap - sm
    gy = PAGE_H - 1.0 * inch - big
    tiles = [(gx, gy, big, GREEN),
             (gx + big + gap, gy + big - sm, sm, SLATE),
             (gx + big + gap, gy, sm, colors.HexColor("#232528")),
             (gx, gy - gap - sm, sm, SLATE),
             (gx + sm + gap, gy - gap - sm, sm, colors.HexColor("#8E2A2E")),
             (gx + big + gap, gy - gap - sm, sm, colors.HexColor("#26282B"))]
    for x, y, s, col in tiles:
        c.setFillColor(col)
        c.rect(x, y, s, s, stroke=0, fill=1)
    # platter mark, drawn as vectors so it stays sharp at any zoom
    cx, cy = gx + big / 2, gy + big / 2
    c.setStrokeColor(colors.white)
    c.setLineWidth(big * 0.075)
    c.circle(cx, cy, big * 0.29, stroke=1, fill=0)
    c.setFillColor(colors.white)
    c.circle(cx, cy, big * 0.085, stroke=0, fill=1)
    x = MARGIN_X
    c.setFillColor(colors.white)
    c.setFont("InterDisplay-ExtraLight", 50)
    c.drawString(x, 3.95 * inch, "Xbox One")
    c.drawString(x, 3.2 * inch, "HDD Tool")
    c.setFillColor(GREEN_HI)
    c.rect(x, 2.95 * inch, 64, 3.5, stroke=0, fill=1)
    c.setFont("Inter-Light", 15)
    c.setFillColor(colors.HexColor("#C9CDD1"))
    c.drawString(x, 2.5 * inch, "User manual")
    c.setFont("Inter-Regular", 9.5)
    c.setFillColor(colors.HexColor("#9AA0A6"))
    c.drawString(x, 1.25 * inch, f"Version {VERSION}")
    c.drawString(x, 1.05 * inch, "Upgrade, build and repair Xbox One internal hard drives on Windows 10 and 11.")
    c.setFillColor(colors.HexColor("#6F757B"))
    c.setFont("Inter-Regular", 7.5)
    c.drawString(x, 0.6 * inch, "Not affiliated with or endorsed by Microsoft. Xbox is a trademark of the Microsoft group of companies.")
    c.restoreState()


def draw_body(c, doc):
    c.saveState()
    y = PAGE_H - 0.55 * inch
    c.setFillColor(GREEN)
    c.rect(MARGIN_X, y - 1, 6, 6, stroke=0, fill=1)
    c.setFont("Inter-Medium", 7.5)
    c.setFillColor(MUTED)
    c.drawString(MARGIN_X + 12, y, "Xbox One HDD Tool")
    c.drawRightString(PAGE_W - MARGIN_X, y, doc.chapter)
    c.setStrokeColor(RULE)
    c.setLineWidth(0.5)
    c.line(MARGIN_X, 0.6 * inch, PAGE_W - MARGIN_X, 0.6 * inch)
    c.drawString(MARGIN_X, 0.42 * inch, f"User manual, version {VERSION}")
    c.drawRightString(PAGE_W - MARGIN_X, 0.42 * inch, str(doc.page - 1))
    c.restoreState()


# ---- Content -------------------------------------------------------------------------------
def P(t, st=body):
    return Paragraph(t, st)


def chapter(title, intro=None):
    out = [PageBreak(), ChapterTitle(title), Spacer(1, 6)]
    if intro:
        out.append(P(intro, lead))
    return out


def build():
    s = []
    s += [NextPageTemplate("body"), PageBreak()]

    toc = TableOfContents()
    toc.levelStyles = [toc1]
    toc.dotsMinLevel = 0
    s += [P("Contents", h1), Spacer(1, 4), toc, Spacer(1, 28),
          Callout("danger", "Building, wiping and restoring erase the selected drive completely. Read the disk number "
                            "and model on the confirmation screen before you continue. Keep your original drive "
                            "untouched until the new one reaches the dashboard.", title="Before you begin"),
          Callout("warn", "This software is provided as is, without warranty of any kind. You use it at your own risk. "
                          "Back up anything you want to keep. Not affiliated with or endorsed by Microsoft.",
                  title="Disclaimer")]

    # 1 -------------------------------------------------------------------------------------
    s += chapter("Introduction", "Xbox One HDD Tool prepares a hard drive or SSD so an Xbox One, One S or One X can use "
                 "it as its internal drive. Use it to move to a bigger drive, replace a failed one, or repair one that "
                 "no longer starts.")
    s += [P("It produces exactly the same partition layout, sizes and GUIDs as the community scripts it is built on, "
            "and adds checks at every step so mistakes are caught before they cost you anything.")]
    s += [P("What it can do", h2)]
    s += table([["Task", "What happens"],
                ["Upgrade", "Builds a new, bigger drive and copies your games, apps and system files from the original."],
                ["New drive", "Builds a factory-style 500 GB, 1 TB or 2 TB drive when the original is dead or missing."],
                ["USB update", "Prepares a USB stick with the official Offline System Update (OSU1) for the console."],
                ["Fix GUIDs", "Writes the real Xbox drive identity without touching files. The second half of an upgrade."],
                ["Back up and Restore", "Copies Xbox partitions to a folder on your PC and back."],
                ["Check", "Finds and repairs file system errors on every Xbox partition."],
                ["Wipe", "Removes everything, leaving an empty disk."],
                ["Series X|S drive", "Backs up, clones or restores a Series X or Series S internal SSD sector by sector. "
                                     "Experimental."]], [1.35 * inch, None])
    s += [P("What you need", h2)]
    s += bullets(["A PC with Windows 10 or Windows 11 and an administrator account.",
                  "A way to connect drives: a SATA-to-USB adapter or dock, or a spare SATA port inside a desktop PC. "
                  "3.5-inch drives need an adapter with its own power supply.",
                  "For an upgrade: the original and the new drive connected at the same time.",
                  "A new drive of 500 GB or more. A 2.5-inch drive must fit the console's drive bay.",
                  "Torx screwdrivers and a plastic opening tool. Follow a teardown guide for your console model.",
                  "A USB stick of 8 GB or more for the Offline System Update."])

    # 2 -------------------------------------------------------------------------------------
    s += chapter("Installing and starting", "Pick one of the three downloads. All three are the same app.")
    s += table([["Download", "Best for"],
                [f"XboxHddTool-{VERSION}-Setup.msi", "Most people. Installs to Program Files and adds a Start menu entry. "
                                                    "Uninstall it from Settings, Apps."],
                [f"XboxHddTool-{VERSION}-Portable.exe", "A single file that runs from anywhere, including a USB stick. "
                                                       "Nothing is installed."],
                [f"XboxHddTool-{VERSION}-Script.zip", "Advanced users who want to read or change the PowerShell source. "
                                                     "Start it with <i>Start Xbox HDD Tool.cmd</i>."]],
                [2.35 * inch, None], mono_cols=(0,))
    s += [P("First launch", h2)]
    s += steps(["Run the installer or the portable app.",
                "Windows asks for administrator rights. Choose <b>Yes</b>. The tool needs them to read and partition drives.",
                "If Microsoft Defender SmartScreen says it protected your PC, select <b>More info</b>, then <b>Run anyway</b>. "
                "This appears because the app is not code-signed, not because anything was detected.",
                "The home screen opens and lists your connected drives within a few seconds."])
    s += [Callout("tip", "If you start the tool while it is already open, the existing window comes to the front. "
                         "If the app ever fails to open, it now tells you why, and writes a short trace to "
                         "<i>%LOCALAPPDATA%\\XboxHddTool\\logs\\startup.log</i>.")]
    s += [P("Where things are kept", h2)]
    s += table([["What", "Where"],
                ["Task logs", "%LOCALAPPDATA%\\XboxHddTool\\logs"],
                ["Startup trace", "%LOCALAPPDATA%\\XboxHddTool\\logs\\startup.log"],
                ["Test drive files", "%LOCALAPPDATA%\\XboxHddTool\\test-drives"],
                ["Default backup folder", "Documents\\Xbox HDD Backup"]], [1.6 * inch, None], mono_cols=(1,))

    # 3 -------------------------------------------------------------------------------------
    s += chapter("A tour of the app", "The layout follows the Xbox One dashboard: a row of pivots across the top and "
                 "large tiles below.")
    s += [P("Home", h2),
          P("The big green tile starts an upgrade. The other tiles open each task. On the right you'll find what you "
            "need before you start, the list of connected drives, test drives, and a button that opens the logs folder.")]
    s += [P("Task pages", h2),
          P("Every task page has the same shape. On the left you pick drives and options. On the right, the "
            "<b>Review</b> panel sums up what will happen and shows the new partition layout. The button at the "
            "bottom stays disabled until everything is ready, and the line above it explains what is missing. "
            "<b>How this works</b>, or F1, opens the matching guide.")]
    s += [P("Drive tiles", h2), P("Each drive appears as a tile with its size, model and serial number, and a bar that shows its partitions in "
                                  "colour. The line at the bottom tells you what the tool found:")]
    s += table([["Status", "Meaning"],
                ["Xbox One drive, identifies as 1 TB", "A complete Xbox drive with the real GUIDs."],
                ["Xbox layout with temporary GUIDs", "Built by Upgrade. Run Fix GUIDs before using it in the console."],
                ["Empty drive", "No partitions. Ready to build."],
                ["Windows drive. Protected.", "Holds Windows or drive C:. It can never be selected."],
                ["Has data Windows can't read", "Not empty, even though Windows sees no partitions. Possibly a Series X|S "
                                                 "drive: back it up before doing anything else."],
                ["Test drive (blue label)", "A virtual practice drive. See the chapter on test drives."]],
                [2.3 * inch, None])
    s += [P("The run screen", h2),
          P("While a task runs, the screen switches to a full-screen progress view modelled on the console's own "
            "update screen: a large percentage, the current step, a list of all steps on the right, and the live "
            "log underneath. <b>Stop</b> finishes the current step safely, then stops. When the task ends you'll "
            "see what to do next.")]

    # 4 -------------------------------------------------------------------------------------
    s += chapter("Upgrade to a bigger drive", "Copies everything from the original drive to a new, larger one. It "
                 "takes two passes: Upgrade, then Fix GUIDs once the original is disconnected.")
    s += [P("Run the upgrade", h2)]
    s += steps(["Turn the console off completely: hold the power button for 10 seconds, then unplug it.",
                "Open the console, remove the original drive, and connect it and the new drive to the PC.",
                "Go to <b>upgrade</b>. Under <i>Original Xbox drive</i>, pick the drive marked as an Xbox One drive.",
                "Under <i>New drive</i>, pick the drive to build. It will be erased.",
                "Choose a layout. For drives up to 2 TB, pick the largest standard layout that fits. For bigger drives "
                "pick <i>Use the whole drive</i>, identified as 2 TB.",
                "Leave <i>Copy games and apps</i> on to keep everything installed, or turn it off to copy only system files.",
                "Select <b>Erase and copy</b> and confirm. Keep the PC awake until it finishes."])
    s += [P("Finish with Fix GUIDs", h2)]
    s += steps(["When the run screen says All done, close the tool and disconnect the <b>original</b> drive.",
                "Open the tool, go to <b>fix GUIDs</b> and pick the new drive. It shows as having temporary GUIDs.",
                "Keep the suggested identity and select <b>Write GUIDs</b>.",
                "Install the new drive in the console and turn it on."])
    s += [P("Why two passes?", h3),
          P("The console recognises its drive by fixed GUIDs, and every Xbox drive uses the same ones. If two connected "
            "drives share them, Windows takes one offline. So the new drive gets temporary GUIDs while both are "
            "connected, and the real ones once the original is gone.")]
    s += [Callout("tip", "Before anything is erased, the tool checks that each partition's data fits the new layout. "
                         "After copying, it compares every file between the two drives.")]

    # 5 -------------------------------------------------------------------------------------
    s += chapter("Build a new drive", "Creates a factory-style Xbox drive with no files on it. Use it when the "
                 "original has failed or you don't have it.")
    s += steps(["Connect the new drive and go to <b>new drive</b>.",
                "Pick the drive. It will be erased.",
                "Choose the largest standard layout that fits. The console can reset and reformat standard layouts by itself.",
                "Under <i>System files</i>, leave <b>None</b> selected, unless you have a System Update backup of "
                "your own console, made with Back up. In that case choose <b>From a backup</b>.",
                "Select <b>Erase and build</b> and confirm.",
                "When it finishes, select <b>Prepare a USB update next</b> to make the USB stick for the console."])
    s += [P("Standard layouts", h2)]
    s += [layout_bar(PAGE_W - 2 * MARGIN_X, 373760, "500 GB standard: User Content 365 GB"), Spacer(1, 6),
          layout_bar(PAGE_W - 2 * MARGIN_X, 799744, "1 TB standard: User Content 781 GB"), Spacer(1, 6),
          layout_bar(PAGE_W - 2 * MARGIN_X, 1701888, "2 TB standard: User Content 1,662 GB"), Spacer(1, 10)]
    s += [Callout("warn", "On first start, a new drive stops at the console's Troubleshoot screen with an error such as "
                          "E106. That is expected: the console installs its system from the USB stick, as described "
                          "in the next chapter.", title="Expected")]

    # 6 -------------------------------------------------------------------------------------
    s += chapter("Prepare a USB update", "Makes a USB stick with the official Offline System Update (OSU1). The console "
                 "uses it to install its system software on a new drive, or to repair one that shows an E1xx error.")
    s += [P("Make the stick", h2)]
    s += steps(["Plug in a USB stick of 8 GB or more. Everything on it will be erased.",
                "Go to <b>usb update</b> and pick the stick.",
                "Select <b>Download OSU1 from Xbox</b> and download the update. Then select <b>Browse</b> and choose "
                "the zip. You don't need to extract it.",
                "Select <b>Erase and prepare stick</b> and confirm.",
                "The tool formats the stick as NTFS, copies the <i>$SystemUpdate</i> folder to its root, and checks "
                "every file against the download."])
    s += [P("Install it on the console", h2)]
    s += steps(["Eject the stick safely, then plug it into the console with the new drive installed.",
                "Open the Startup Troubleshooter: hold <b>Pair</b> and <b>Eject</b>, then press <b>Power</b>. On consoles "
                "without an Eject button, hold only Pair. Keep holding for 10 to 15 seconds, until you hear a second "
                "power-up tone. If the console already shows the Troubleshoot screen, skip this step.",
                "Choose <b>Offline system update</b> and follow the prompts. The console restarts, and the first boot can "
                "show a black screen for several minutes."])
    s += [Callout("tip", "If Offline system update is greyed out, the console can't read the stick. Prepare it again, "
                         "or try another stick."),
          Callout("warn", "Original Xbox One consoles on a very old system version may need OSU2 or OSU3 before OSU1. "
                          "The Xbox download page explains which file you need.")]

    # 7 -------------------------------------------------------------------------------------
    s += chapter("Fix, back up, check and wipe")
    s += [P("Fix GUIDs", h2),
          P("Writes the real Xbox disk and partition GUIDs without formatting. Run it after Upgrade, or on any Xbox drive "
            "the console does not recognise. Disconnect your original drive first: the tool refuses to write GUIDs "
            "that another connected drive already uses.")]
    s += steps(["Go to <b>fix GUIDs</b> and pick the drive.",
                "Keep the identity marked <i>Matches this drive</i>, unless you know it was built as a different size.",
                "Select <b>Write GUIDs</b>."])
    s += [P("Back up and Restore", h2),
          P("<b>Back up</b> copies System Update, about 2 to 5 GB, or every partition to a folder on your PC. <b>Restore</b> "
            "copies a backup folder back onto an Xbox drive. Backups use the same folder names as the original "
            "<i>create_xbox_drive.bat</i>, such as System_Update, so backups made with either tool work in both.")]
    s += [P("Upgrading with only one adapter", h3)]
    s += steps(["Back up System Update, or all partitions, from the original drive.",
                "Swap the original for the new drive.",
                "Build a new drive with System files set to From a backup.",
                "If you backed up all partitions, run Restore with All partitions selected."])
    s += [P("Check for errors", h2),
          P("Runs <i>chkdsk /f</i> on each Xbox partition. Try it when games won't launch, installs fail, or the "
            "console asks to reset the drive. A large User Content partition can take a long time to check.")]
    s += [P("Wipe a drive", h2),
          P("Removes every partition and GUID and leaves an empty disk. Use it to start over after an interrupted "
            "build, or to reuse an old Xbox drive in a PC.")]

    # 7b ------------------------------------------------------------------------------------
    s += chapter("Xbox Series X|S drives", "Series X and Series S consoles tie their internal SSD to the console and start "
                 "up from a hidden area on it. This task makes and restores complete, sector-by-sector copies of that drive.")
    s += [P("What is known", h2)]
    s += table([["Situation", "Result"],
                ["Clone of the console's own SSD", "Boots that console in public tests."],
                ["SSD from another console", "Does not boot."],
                ["Series X SSD in a Series S", "Not accepted as the internal drive."],
                ["Blank or standard M.2 2230 SSD", "May be rejected (E109). The originals are a WD SN530 variant."],
                ["Larger replacement SSD", "Not confirmed. A clone works, but the extra space stays unused."],
                ["Dead drive with no backup", "No public way to recreate its console-specific data."]],
                [2.2 * inch, None])
    s += [Callout("danger", "When the SSD is connected to a PC, Windows may offer to initialise it. Choose <b>Cancel</b>. "
                            "Initialising destroys data that cannot be recreated.", title="Never initialise")]
    s += [P("Back up first", h2)]
    s += steps(["Remove the SSD from the console following a teardown guide for your model, and connect it with an "
                "M.2 NVMe USB enclosure that accepts 2230 drives.",
                "Go to <b>series x|s</b>, choose <b>Back up to an image</b>, select the drive, and choose where to save the "
                "image. It needs as much free space as the drive's size, about 1 TB for a Series X.",
                "Start. The drive is taken offline in Windows so nothing can write to it, every sector is read, and the "
                "image is checked against what was read with SHA-256.",
                "Keep the <i>.img</i> file with its <i>.json</i> and <i>.sha256</i> files, and copy them to a second place."])
    s += [P("Clone or restore", h2)]
    s += steps(["Connect a replacement SSD, ideally the same model and at least the same size.",
                "Choose <b>Clone to another drive</b> to copy straight from the original, or <b>Restore an image</b> to "
                "write a saved image.",
                "Confirm. The replacement is erased, written sector by sector and verified.",
                "The replacement is left offline in Windows so nothing can change it. Install it in the same console."])
    s += [P("Salvaging a failing drive", h2),
          P("If an area can't be read, the tool retries it one sector at a time, keeps everything readable, fills only "
            "the sectors that still fail with zeros, and lists them in the log and the <i>.json</i> file. If those sectors "
            "are in the system area the copy may not boot, but it is the best copy possible. Make it before the drive "
            "gets worse.")]
    s += [Callout("warn", "This feature is experimental and hasn't yet been tried with a real Series X|S SSD. Rehearse "
                          "with the 8 GB test drive first, and keep the original drive until a copy has booted.",
                  title="Experimental")]

    # 8 -------------------------------------------------------------------------------------
    s += chapter("Practise with test drives", "Test drives are virtual hard disks stored as files on your PC. Windows "
                 "treats them exactly like real drives, so you can rehearse every task without touching hardware.")
    s += steps(["On home, under <b>Test drives</b>, select <b>Create</b> next to the 500 GB test drive.",
                "Build it with <b>new drive</b>. It plays the part of your original drive.",
                "Create the 2 TB test drive and run <b>upgrade</b> from the 500 GB one to it.",
                "On home, select <b>Disconnect</b> next to the 500 GB test drive, as if unplugging the original.",
                "Run <b>fix GUIDs</b> on the 2 TB test drive. Try check and wipe as well.",
                "When you're done, select <b>Delete test drive files</b>."])
    s += [Callout("tip", "While any test drive is connected, a lock on home lets tasks change only test drives. It stops "
                         "a rehearsal from erasing a real drive by mistake. Turn it off when you're ready to work on "
                         "real hardware.", title="Test-drive lock"),
          P("Test drive files start tiny and grow only with the data written to them. Windows disconnects them when it "
            "restarts; select Connect to bring them back. A 4 TB test drive shows how drives over 2 TB are handled, "
            "and an 8 GB test drive is for rehearsing the Series X|S tasks without copying hundreds of gigabytes.")]

    # 9 -------------------------------------------------------------------------------------
    s += chapter("How the tool keeps your data safe")
    s += table([["Safeguard", "What it does"],
                ["Protected drives", "Drives holding Windows or drive C: can never be selected."],
                ["Typed confirmation", "Erasing needs the disk number typed in. A real Xbox drive needs "
                                       "<b>ERASE MY XBOX DRIVE</b>, and the confirmation shows how much data is on it."],
                ["Identity check", "Before every write, the tool confirms it is still the same physical drive you "
                                   "picked. If a drive was replugged or renumbered, it stops before writing."],
                ["GUID conflict check", "Refuses to write disk or partition GUIDs that another connected drive already uses."],
                ["Checked before erasing", "An upgrade confirms the original's data fits the new layout before anything "
                                           "is erased."],
                ["Read-back verification", "After writing, the partition table is read back and every offset, size, type, "
                                           "GUID and name is compared. Formatting is checked the same way."],
                ["Copy verification", "Every copy is followed by a comparison pass, and USB update files are checked "
                                      "with SHA-256."],
                ["Test-drive lock", "While test drives are connected, only test drives can be changed."],
                ["Unreadable-data check", "A drive with data Windows can't read is never shown as empty, and erasing it "
                                          "needs <b>ERASE DISK n</b> typed in."]],
                [1.7 * inch, None])
    s += [P("How the disk is written", h2),
          P("The partition table is created through Windows' own partition manager rather than by typing answers into a "
            "command-line partitioning tool. One operation writes the disk GUID and all five partitions with their "
            "exact offsets, sizes, types, GUIDs and names, and Windows is notified of the change straight away.")]

    # 10 ------------------------------------------------------------------------------------
    s += chapter("Troubleshooting")
    issues = [
        ("The console shows E100, E101, E102 or E106",
         "The system software is missing or damaged. Prepare a USB update and choose Offline system update on the "
         "Troubleshoot screen. This is normal for a newly built drive."),
        ("Windows asks to initialise a disk", "Choose Cancel. It is probably an Xbox Series X|S drive, or another "
         "drive Windows can't read. Initialising it destroys data."),
        ("A drive does not appear", "Select Refresh drives. 3.5-inch drives need a powered adapter. Try another port or "
         "cable, and check Disk Management: if the drive shows as Offline, right-click it and choose Online."),
        ("The button stays disabled", "Read the line above the button: it says exactly what is missing or blocked, for "
         "example a GUID conflict or the test-drive lock."),
        ("The drive list changed", "A drive was unplugged or renumbered after you picked it. Nothing was written. "
         "Select Refresh drives and pick it again."),
        ("The partition table does not match", "Windows reported something different from what was written. Nothing "
         "was formatted. Reconnect the drive and run the task again. If it keeps happening, try another adapter."),
        ("Copy finished with warnings", "Some files could not be read, usually because of bad sectors on the original "
         "drive. The log lists them. Games can be downloaded again."),
        ("The app doesn't open", "Start it again. If it still fails, it shows the reason, and "
         "%LOCALAPPDATA%\\XboxHddTool\\logs\\startup.log records each step of the launch. Include that file when "
         "asking for help."),
        ("Drives over 2 TB", "The console uses at most about 1.9 TB of an internal drive for games and apps. The rest "
         "stays unused. External USB drives for games do not have this limit."),
    ]
    for q, a in issues:
        s += [KeepTogether([P(q, h3), P(a)])]

    # 11 ------------------------------------------------------------------------------------
    s += chapter("Reference")
    s += [P("Partition layout", h2)]
    s += table([["", "Partition", "Size", "Partition GUID"],
                [swatch(PART["Temp Content"]), "Temp Content", "41 GB (41,984 MB)", "B3727DA5-A3AC-4B3D-9FD6-2EA54441011B"],
                [swatch(PART["User Content"]), "User Content", "Depends on layout", "869BB5E0-3356-4BE6-85F7-29323A675CC7"],
                [swatch(PART["System Support"]), "System Support", "40 GB (40,960 MB)", "C90D7A47-CCB9-4CBA-8C66-0459F6B85724"],
                [swatch(PART["System Update"]), "System Update", "12 GB (12,288 MB)", "9A056AD7-32ED-4141-AEB1-AFB9BD5565DC"],
                [swatch(PART["System Update 2"]), "System Update 2", "7 GB (7,168 MB)", "24B2197C-9D01-45F9-A8E1-DBBCFA161EB2"]],
                [0.3 * inch, 1.25 * inch, 1.35 * inch, None], mono_cols=(3,))
    s += [P("Disk identities", h2)]
    s += table([["Identity", "User Content", "Disk GUID"],
                ["500 GB", "365 GB (373,760 MB)", "A2344BDB-D6DE-4766-9EB5-4109A12228E5"],
                ["1 TB", "781 GB (799,744 MB)", "25E8A1B2-0B2A-4474-93FA-35B847D97EE5"],
                ["2 TB", "1,662 GB (1,701,888 MB)", "5B114955-4A1C-45C4-86DC-D95070008139"],
                ["Use the whole drive", "Remaining space, up to 1,947 GB", "Any of the three"]],
                [1.35 * inch, 1.75 * inch, None], mono_cols=(2,))
    s += [P("All partitions are NTFS, of type Microsoft basic data, and start at 1 MiB. Temporary GUIDs used during an "
            "upgrade are listed in the source code.", small)]
    s += [P("Platform support", h2),
          P("The tool runs on Windows 10 and 11 (64-bit). macOS cannot create or write NTFS drives without third-party "
            "drivers, so Mac users should run the tool in a Windows virtual machine such as Parallels, VMware Fusion "
            "or UTM, with the drive passed through over USB. A web version is not possible: browsers are not allowed "
            "to partition drives or write file systems.")]
    s += [P("Credits", h2),
          P("Juvenal of Team Xecuter wrote the first working script. Ludvik Jerabek wrote the bash version, XFiX the "
            "Windows batch version and its guides, and A1DR1K discovered what separates 500 GB, 1 TB and 2 TB drives.")]
    return s


if __name__ == "__main__":
    doc = ManualDoc(OUT)
    story = [NextPageTemplate("cover"), Spacer(1, 1)] + build()
    doc.multiBuild(story)
    print("wrote", OUT)
