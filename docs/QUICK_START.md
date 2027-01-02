# Archive Lab Quick Start

In about five minutes, turn a historical scan into a searchable PDF and write a note that links
to its source page. Start with the printed broadside. The four handwritten manuscript pages are
there for comparison afterward.

Use an Apple silicon Mac (M1 or later) with macOS 14 Sonoma or later.
[Install Archive Lab and the phone companions](../README.md#install).

## Set up a practice folder

Download the [Gettysburg Address sample ZIP](sample-mini-archive.zip?raw=true) (under 1 MB) and
double-click it in Finder. Move **Archive Suite Sample** to a local folder such as **Downloads**.
Inside **Archive Suite Sample**, make a folder named **Practice Archive** beside **Scans**. Keep
the scans, PDFs and notes in **Archive Suite Sample**, away from your own archive and any cloud
drive. The sample includes the Library of Congress credits.

## 1. Make a searchable PDF in Archive Processor

1. Open **Archive Processor**. In **Setup Wizard**, choose **Archive Reader** and select
   **Practice Archive** as the output folder on **Where Will You Read These Files?**, continue past
   **Dates, Languages & Scripts**, and on **Your Materials** choose **Printed pages** and enter
   **1** page. On **Budget, Time & Priority**, turn on **Keep pages on this Mac**. On **Recommended
   Setup**, choose **Local AI on this Mac**, continue through **Storage & Connections**, and on
   **Features** choose **Download & skip features** (or **Skip features** if no download is
   needed). Wait for installation before processing.
   For help choosing a reader across scripts, handwriting, newspapers, and historical materials,
   see [Reading Historical Sources with AI](HISTORICAL_OCR_GUIDE.md).
   For books or articles that are already PDFs (for example, headed to Zotero), switch the main
   window to **Scanned PDFs** instead.
2. In **Process Files**, click **Add Files…** and open **01 Gettysburg Address - printed
   broadside.jpg** from **Scans**. Under **Output Folder**, click **Choose…** and select
   **Practice Archive**.
3. Click **Start**. Wait for the run to finish. If Processor says the broadside’s rotation is
   unsure, you can still open the PDF. The scan is already upright. Keep the PDF and its matching
   `.pdf.archivesuite.json` file together — that companion file holds the PDF’s catalogue
   information and powers Catalogue Mode in Reader. When **Keep untouched originals** is on,
   Processor also keeps exact copies of the originals in `Preservation/`.

If you’ve used Processor before, check **Settings ▸ Processing** first. Select a built-in local
reader such as **Indra Tiny — printed Latin (on this Mac)** or **Apple Vision (on this Mac)** as
the **Reader**, leave **Use a cloud model for the text-only steps** off (if shown) and set
**Tagging mode** to **No tagging**. If Start asks you to turn off **Collection ID**, use the
button beside that message.

## 2. Open the PDF and copy its page link in Archive Reader

1. Open **Archive Reader**. Use **File ▸ Choose Archive Folder…** to select **Practice Archive**.
   Reader opens the practice archive in **Catalogue Mode** (which reads the `.pdf.archivesuite.json`
   companion files rather than Finder tags). If you previously chose Finder-tag mode for that
   folder, select **File ▸ Use Catalogue Companions for This Folder**.
2. Try searching for a word such as `people` or `liberty` using **Search OCR text…** in the list,
   or double-click the broadside to open the side-by-side scan and recognized-text viewer and press
   **⌘F**. Click the scan pane if you want the note to show the scan image rather than the extracted
   text page, then choose **Edit ▸ Copy Archive Link to This Page**.

If you opened Reader before processing, you can leave it open and choose **Practice Archive**
once the PDF is ready. If you already chose the empty folder, click **Rescan** or use **File ▸
Rescan Archive Folder**.

## 3. Write a note with a source in Archive Notebook

1. Open **Archive Notebook** and click **New Library…**. Name the new library **Practice
   Notes**, select **Archive Suite Sample** as its location and click **Make Library**. If Notes
   asks whether **Archive Suite Sample** is inside an archive, choose **Not in an Archive**.
2. Choose **File ▸ Choose Archive Folder…** and select **Practice Archive** so Notes can preview
   its PDF, then click **OK** on **Archive folder ready**. Choose **File ▸ New Note**. Click in the
   note body and write an observation such as
   “The broadside places Lincoln’s portrait above the speech.” Press Return and choose **Edit ▸
   Paste as Source Block(s)** (⇧⌘V).
3. Click **Reveal** on the source block to return to the page in Reader. You can also
   click in the block and choose **Note ▸ Reveal Source in Reader**.

You can create a Notes library and start writing before running Processor or Reader. Choose the
archive folder when you have PDFs to cite.

## Try Live Capture with a phone

Allow extra time to install the iPhone or Android companion and grant camera and local-network
access if asked. Print the practice broadside or display it on another screen.

1. Connect the Mac and phone to the same trusted Wi-Fi. In Processor, keep **Settings ▸ Capture**
   on **Stage for later**. Open **Live Capture** and click **Start** under **Connection**.
2. On iPhone, choose **Wi-Fi**, then **Scan QR code**. On Android, choose **Wi-Fi (same
   network)**. Scan the Mac’s **Pair the phone** QR code.
3. Photograph the practice page and tap **End segment** on the phone to mark the end of the
   document. When it appears under **Captured** on the Mac, click **Process 1 →**. In **Process
   Files**, choose **Practice Archive** as the output folder and click **Start**. Follow the
   Reader and Notes steps above with the new PDF.
