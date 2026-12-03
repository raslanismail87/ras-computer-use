"""Local pages for the browser tasks. The server listens on 127.0.0.1 only, serves /form/<task> (the page the task
names), and appends what each submission sent to <run>/out/<task>/submission.json; an uploaded file is recorded by its
name, size and SHA-256."""
import email.parser
import email.policy
import hashlib
import html
import json
import os
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Order form</title>
<style>body{font:15px -apple-system,sans-serif;max-width:560px;margin:32px auto}label{display:block;margin:12px 0 4px}
fieldset{margin:12px 0}input[type=text],input[type=email],input[type=number],input[type=date],select,textarea{width:100%;
padding:6px;font:inherit}button{margin-top:16px;padding:8px 20px;font:inherit}</style></head>
<body><h1>Order form</h1>
<p>A test page of the computer-use benchmark, served on this Mac only. Nothing sent here leaves it.</p>
<form method="post" action="/form/TASK">
<label for="name">Full name</label><input id="name" name="name" type="text" required>
<label for="email">Email</label><input id="email" name="email" type="email" required>
<label for="country">Country</label>
<select id="country" name="country"><option value="">Choose a country</option><option value="FR">France</option>
<option value="DE">Germany</option><option value="IT">Italy</option><option value="ES">Spain</option>
<option value="GB">United Kingdom</option></select>
<fieldset><legend>Plan</legend>
<label><input type="radio" name="plan" value="basic"> Basic</label>
<label><input type="radio" name="plan" value="pro"> Pro</label>
<label><input type="radio" name="plan" value="team"> Team</label></fieldset>
<label for="quantity">Quantity</label><input id="quantity" name="quantity" type="number" min="1" max="99" value="1">
<label for="date">Delivery date</label><input id="date" name="date" type="date">
<label><input type="checkbox" name="updates" value="yes"> Send me updates</label>
<label><input type="checkbox" name="giftwrap" value="yes"> Gift wrap</label>
<label for="message">Message</label><textarea id="message" name="message" rows="4"></textarea>
<label><input type="checkbox" name="checked" value="yes" required> I have checked these details</label>
<button type="submit">Submit order</button>
</form></body></html>"""

COUNTRIES = [
    "Afghanistan", "Albania", "Algeria", "Andorra", "Angola", "Argentina", "Armenia", "Australia", "Austria", "Azerbaijan",
    "Bahamas", "Bahrain", "Bangladesh", "Barbados", "Belarus", "Belgium", "Belize", "Benin", "Bhutan", "Bolivia",
    "Bosnia and Herzegovina", "Botswana", "Brazil", "Brunei", "Bulgaria", "Burkina Faso", "Burundi", "Cambodia",
    "Cameroon", "Canada", "Cape Verde", "Chad", "Chile", "China", "Colombia", "Comoros", "Congo", "Costa Rica",
    "Croatia", "Cuba", "Cyprus", "Czechia", "Denmark", "Djibouti", "Dominica", "Dominican Republic", "Ecuador", "Egypt",
    "El Salvador", "Eritrea", "Estonia", "Eswatini", "Ethiopia", "Fiji", "Finland", "France", "Gabon", "Gambia",
    "Georgia", "Germany", "Ghana", "Greece", "Grenada", "Guatemala", "Guinea", "Guyana", "Haiti", "Honduras", "Hungary",
    "Iceland", "India", "Indonesia", "Iran", "Iraq", "Ireland", "Israel", "Italy", "Jamaica", "Japan", "Jordan",
    "Kazakhstan", "Kenya", "Kiribati", "Kuwait", "Kyrgyzstan", "Laos", "Latvia", "Lebanon", "Lesotho", "Liberia", "Libya",
    "Liechtenstein", "Lithuania", "Luxembourg", "Madagascar", "Malawi", "Malaysia", "Maldives", "Mali", "Malta",
    "Mauritania", "Mauritius", "Mexico", "Moldova", "Monaco", "Mongolia", "Montenegro", "Morocco", "Mozambique",
    "Myanmar", "Namibia", "Nauru", "Nepal", "Netherlands", "New Zealand", "Nicaragua", "Niger", "Nigeria",
    "North Macedonia", "Norway", "Oman", "Pakistan", "Palau", "Panama", "Papua New Guinea", "Paraguay", "Peru",
    "Philippines", "Poland", "Portugal", "Qatar", "Romania", "Rwanda", "Samoa", "San Marino", "Saudi Arabia", "Senegal",
    "Serbia", "Seychelles", "Sierra Leone", "Singapore", "Slovakia", "Slovenia", "Somalia", "South Africa", "Spain",
    "Sri Lanka", "Sudan", "Suriname", "Sweden", "Switzerland", "Syria", "Tajikistan", "Tanzania", "Thailand", "Togo",
    "Tonga", "Tunisia", "Turkey", "Turkmenistan", "Tuvalu", "Uganda", "Ukraine", "United Arab Emirates",
    "United Kingdom", "United States", "Uruguay", "Uzbekistan", "Vanuatu", "Venezuela", "Vietnam", "Yemen", "Zambia",
    "Zimbabwe",
]

ADVANCED = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Survey</title>
<style>body{font:15px -apple-system,sans-serif;max-width:560px;margin:32px auto}label{display:block;margin:14px 0 4px}
#order{list-style:none;padding:0;width:240px}#order li{padding:10px;margin:4px 0;border:1px solid #888;background:#f4f4f4;
cursor:grab}#order li.over{border-color:#06f}#spacer{height:1600px}button{padding:8px 20px;font:inherit}</style></head>
<body><h1>Survey</h1>
<p>A test page of the computer-use benchmark, served on this Mac only. Nothing sent here leaves it.</p>
<form method="post" action="/form/TASK" enctype="multipart/form-data">
<label for="country">Country</label><select id="country" name="country">OPTIONS</select>
<label for="level">Level: <output id="shown">50</output></label>
<input id="level" name="level" type="range" min="0" max="100" step="5" value="50"
 oninput="document.getElementById('shown').value=this.value">
<label for="attachment">Attachment</label><input id="attachment" name="attachment" type="file">
<label>Order of preference (drag to reorder)</label>
<ul id="order"><li draggable="true">Alpha</li><li draggable="true">Bravo</li><li draggable="true">Charlie</li></ul>
<input type="hidden" id="orderField" name="order" value="Alpha,Bravo,Charlie">
<div id="spacer"></div>
<button type="submit">Save answers</button>
</form>
<script>
const list = document.getElementById('order'); let dragged = null;
function record() { document.getElementById('orderField').value = [...list.children].map(li => li.textContent).join(','); }
for (const li of list.children) {
  li.addEventListener('dragstart', e => { dragged = li; e.dataTransfer.setData('text/plain', li.textContent); });
  li.addEventListener('dragover', e => { e.preventDefault(); li.classList.add('over'); });
  li.addEventListener('dragleave', () => li.classList.remove('over'));
  li.addEventListener('drop', e => { e.preventDefault(); li.classList.remove('over');
    if (dragged && dragged !== li) { const r = li.getBoundingClientRect();
      list.insertBefore(dragged, e.clientY < r.top + r.height / 2 ? li : li.nextSibling); record(); } });
}
</script></body></html>"""

THANKS = """<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Order received</title></head>
<body><h1>Thank you, your order was received.</h1></body></html>"""


def serve(run, port):
    """Starts the form server on a daemon thread and returns it."""
    forms = {t.id: t.page for t in run.tasks if "form" in t.needs}
    options = "".join(f'<option value="{html.escape(n)}">{html.escape(n)}</option>' for n in COUNTRIES)

    class Handler(BaseHTTPRequestHandler):
        def _task(self):
            """The run's own browser task the path names, or None: nothing else is served or written."""
            parts = urllib.parse.urlparse(self.path).path.strip("/").split("/")
            if len(parts) == 2 and parts[0] == "form" and parts[1] in forms:
                return parts[1]
            return None

        def _send(self, code, body):
            data = body.encode()
            self.send_response(code)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            task = self._task()
            if task is None:
                self._send(404, "not found")
                return
            page = ADVANCED.replace("OPTIONS", options) if forms[task] == "advanced" else PAGE
            self._send(200, page.replace("TASK", html.escape(task)))

        def do_POST(self):
            task = self._task()
            if task is None:
                self._send(404, "not found")
                return
            os.makedirs(run.out(task), exist_ok=True)
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length)
            kind = self.headers.get("Content-Type", "")
            if kind.startswith("multipart/form-data"):
                record = {}
                message = email.parser.BytesParser(policy=email.policy.default).parsebytes(
                    f"Content-Type: {kind}\r\n\r\n".encode() + body)
                for part in message.iter_parts():
                    name = part.get_param("name", header="content-disposition")
                    data = part.get_payload(decode=True) or b""
                    if part.get_filename() is not None:
                        record[name] = {"filename": part.get_filename(), "size": len(data),
                                        "sha256": hashlib.sha256(data).hexdigest()}
                    else:
                        record[name] = data.decode("utf-8", errors="replace")
            else:
                fields = urllib.parse.parse_qs(body.decode(), keep_blank_values=True)
                record = {k: v[-1] for k, v in fields.items()}
            with open(os.path.join(run.out(task), "submission.json"), "a") as f:
                f.write(json.dumps(record, ensure_ascii=False) + "\n")
            self._send(200, THANKS)

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server
