# What Palimpsest does

- **View**: any PDF MuPDF reads, damaged ones repaired on the way; pages,
  contents, links, search, zoom, text selection and copy.
- **Keys and pointers of your system**: the keys that programs on Windows, Linux
  or a Mac have, and a mouse pointer that says what a click or a drag would do
  before you press. F1 lists the keys; [keys and pointers](keys-and-pointers.md)
  has all of them, for each system. Below, Ctrl stands for ⌘ on a Mac.
- **At home on your system**: the title names the file and says when it has
  changes. The window comes back where you left it, F11 fills the screen (⌃⌘F on
  a Mac), and a file dropped on the window opens; a picture dropped on a page is
  put there. The files you had open are where the system keeps such a list: in
  the task bar's menu on Windows, under Recent on Linux, in the Dock and under
  Open Recent on a Mac. A Mac has the menu bar with all of it. The search
  (Ctrl K) shows the file in its folder.
- **Getting about**: Space and Page Down go a window on, the arrow keys a little,
  Home and End to both ends of the file. Alt Left (⌘[ on a Mac) goes back to where
  you clicked a link, and so does the back button of a mouse. Two fingers on a
  touchpad, or Ctrl and the wheel, make the page larger about the pointer. Ctrl+9 shows all of a page, Ctrl+0 the width of it.
- **Dark pages**: in the dark theme pages turn dark too, with light words on
  dark paper. Other colours keep their hue, scans and charts go dark with the
  page, and photographs and maps keep their colours. Only the window shows it:
  the file, what you save and what you export stay as they are. The sun beside
  the zoom, or Ctrl+Shift+L, shows pages in their own colours.
- **Contents**: the file's own outline beside the pages, with the entry you
  are at marked. Add a place to it, by the heading you selected or the line at
  the top of the window; rename, move, nest and remove entries. It is the PDF's
  outline, so other readers show what you made.
- **Bookmarks**: Ctrl+D bookmarks the page, a right click any place on it. They
  are yours: kept beside the settings on your computer and not in the file, so
  a file nobody may change can have them too.
- **Comments**: highlight, underline or strike out what you selected, or take a
  marker from Comment above the pages and drag over one stretch after another;
  put a note anywhere, and write what you think of it. All of them are listed
  beside the pages, with those other people made and the answers to them. They
  are the PDF's own annotations, which other readers show and change too. Your
  name goes on them only if you give one in Settings.
- **Protected files**: asks for the password of a locked file; keeps to what a
  file's owner allowed until you type the owner password; saves with the
  protection kept, removed or set anew.
- **Edit text**: click into a paragraph and type, as in Word. The paragraph
  sets itself again as you go, justified lines stay justified, and when it
  needs another line what is under it makes room. A paragraph with indices,
  exponents or a formula in its lines is set again like any other, and so is
  double-spaced text; the items of a list are paragraphs of their own. A
  letter the file's subset font lacks comes from the same or a similar font
  on your computer, and Palimpsest tells you when it did that.
- **Shape paragraphs**: the paragraph you type in, or pick, has a frame. Drag its
  sides to make it narrower or wider, and its foot to make it higher or lower:
  the text sets itself again inside it. Enter splits a paragraph at the
  cursor, and at its end starts another one under it; Backspace at its start
  or Delete at its end joins it with the one there, and the bar under the page
  has buttons for both. The file remembers what you made of a paragraph.
- **Text over columns and pages**: a paragraph cut by the foot of a column or
  a page is one with its rest at the head of the next. Lines that find no room
  any more go on there, and come back when there is room again; running heads
  and page numbers stay where they are, and a footnote goes to the page that
  has its mark. No page is added: where the last one is full, Palimpsest says
  so. Where pages only look like the next one of a text, the note says that
  lines went there, and "Text runs on to the next page" under Paragraph turns
  it off.
- **What belongs to words goes with them**: links such as citations,
  underlines, highlights and other comments, made here or with another reader,
  stay on their words when these move, also to another page; a note stays beside
  its line, and links and the contents still lead to the right place.
- **Fonts**: while you type, the bar under the page sets what is selected (or
  the whole paragraph) in another font family of your computer, another size,
  bold or italic.
- **Copy and paste**: Ctrl+A selects all the text of the file, or while you edit
  everything on the page. What is picked is copied as its paragraphs read, without
  the breaks between lines; Ctrl+X takes it off the page too, and Ctrl+V puts words
  down where you click next. Pictures are saved to a file, not copied.
- **Add**: new text where you click (drag to give it a width), a picture, or
  your signature, drawn with the mouse or a pen or taken from a picture of it.
  A signature goes on the page as a picture; it is not a digital certificate.
- **Blocks**: a frame shows the paragraph under the pointer. Its edge, and the
  grip beside it, hold it as a whole: a click there picks it, a drag takes it
  elsewhere, and it lines up with what else is on the page. Shift keeps it level
  or straight below, and Escape puts it back while you drag. A drag over empty
  paper picks everything it goes round, Shift and a click one more. The arrow
  keys move what is picked a point at a time, with Alt they size it, and a
  picture is sized by its corners.
- **Linked blocks**: "Continue" lets the text of a block run on in another one,
  on its page or on one of the six after it: click the block it should go on in, or
  drag out a new one where the page is empty. Each block keeps its place and
  its width, the ones before the last keep their height, and words move from
  one to the next as you type or size them. An arrow shows the way the text
  takes. The file remembers it, and you can part the blocks again.
- **Links**: Ctrl+K puts a link on the words you selected, and **Link…** on the
  block or picture you picked: to a web or e-mail address, to a page, or to a
  line you point at. The same way you change a link or take it off, and while
  you edit, Ctrl and a click follows one.
- **Edit the rest**: remove a line or a paragraph; replace or remove a
  picture; fill a form, with Tab from one field to the next. Undo and redo for all of it.
- **Save a picture**: a right click on a picture of a page, in any tool,
  saves it to a file as the PDF holds it: its own pixels, whatever size the
  page shows it at. A JPEG is written byte for byte, anything else as a PNG.
  A figure drawn with lines and shapes is not a picture and has no such
  menu. A file whose owner does not allow copying keeps its pictures.
- **Assistants**: Palimpsest serves 14 tools over MCP (`palimpsest.exe --mcp`
  on Windows, the helper `palimpsest-mcp` beside the app elsewhere), and shows on
  the page what the assistant is at. [How to set one up](assistants.md).
  - It **reads** the text, the comments, the links and the contents.
  - It **extracts** tables, texts and pictures, and opens them beside the pages.
    Each row of a table says where it was read and takes you there, and one
    whose words are not on that page is marked. You copy or save them; nothing
    is written by itself.
  - It **suggests** changes to the text, the pictures, the form, comments,
    links and contents. You go through them one after another under the page,
    each at its place, and accept or dismiss. It can only save a copy.

Not in it: making PDFs from other formats, drawing on a page, answering
somebody's comment, page reorder or merge, signing with a certificate, OCR.
