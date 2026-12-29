"""Loopback-only deterministic test fixture."""
import argparse, html, re, time, socket, pathlib, xml.etree.ElementTree as ET
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from socketserver import TCPServer

samples=pathlib.Path(__file__).resolve().parents[2]/'Packages/LumivoCore/Sources/CameraSimulator/Samples'
jpg=(samples/'frame1.jpg').read_bytes()
mp4=(samples/'clip.mp4').read_bytes()
raw=b'IIU\0'+b'fixture'*1000
class CameraServer(ThreadingHTTPServer):
    def __init__(self, port=0, fault='none', count=1050):
        self.fault = fault
        self.count = count
        self.serial = 0
        super().__init__(('127.0.0.1', port), Handler)

    def server_bind(self):
        # HTTPServer normally looks up the FQDN here. The loopback fixture
        # needs only its numeric address, even on a runner without working DNS.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address

class Handler(BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def log_message(self,*args): pass
    def reply(self,body,status=200,mime='text/xml',headers=None):
        if isinstance(body,str):body=body.encode()
        self.send_response(status)
        self.send_header('Content-Length',str(len(body)))
        self.send_header('Content-Type',mime)
        for key,val in (headers or {}).items():self.send_header(key,val)
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        a=self.server
        if self.path=='/Lumix/Server0/ddd':
            return self.reply('<root><device><modelName>Mock Camera</modelName><UDN>uuid:test</UDN><firmwareVersion>1</firmwareVersion><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>/browse</controlURL></service></device></root>')
        if self.path.startswith('/cam.cgi?mode=accctrl&type=req_acc&'):
            return self.reply({'denied':'err_user_refused','busy':'err_busy'}.get(a.fault,'ok,mock,remote,open,fixture'),200,'text/plain')
        if self.headers.get('X-SESSION_ID')!='fixture':return self.reply('',403)
        if a.fault=='html':return self.reply('<html>Error</html>',200,'text/html')
        if a.fault=='500':return self.reply('',500)
        if a.fault=='redirect':return self.reply('',302,headers={'Location':'http://192.0.2.1/'})
        data,mime=(raw,'application/octet-stream') if '.rw2' in self.path else (mp4,'video/mp4') if '.mp4' in self.path else (jpg,'image/jpeg')
        total=2**32+123 if a.fault=='huge' else len(data)
        start=0
        tag='"fixture-v1"'
        headers={'ETag':tag}
        if self.headers.get('Range') and a.fault!='ignore' and self.headers.get('If-Range',tag)==tag:
            start=int(re.fullmatch(r'bytes=(\d+)-',self.headers['Range'])[1])
            if start>=total:
                return self.reply('',416,headers={**headers,'Content-Range':f'bytes */{total}'})
            headers['Content-Range']=f'bytes {start+int(a.fault=="badRange")}-{total-1}/{total}'
        self.send_response(206 if start else 200)
        self.send_header('Content-Length',str(total-start))
        self.send_header('Content-Type',mime)
        for k,v in headers.items():self.send_header(k,v)
        self.end_headers()
        pos=start
        while pos<total:
            if a.fault=='slow':time.sleep(.03)
            chunk=(data[pos:pos+4096] if pos<len(data) else bytes(min(total-pos,65536)))
            self.wfile.write(chunk)
            pos+=len(chunk)
            if a.fault in ('truncated','drop'):
                self.close_connection=True
                self.connection.shutdown(socket.SHUT_RDWR)
                break
    def do_POST(self):
        a=self.server
        if self.path!='/browse' or self.headers.get('X-SESSION_ID')!='fixture':return self.reply('',403)
        a.serial+=1
        serial=a.serial
        tree=ET.fromstring(self.rfile.read(int(self.headers['Content-Length'])))
        start=int(tree.findtext('.//StartingIndex'))
        limit=int(tree.findtext('.//RequestedCount'))
        rows=[]
        total=a.count
        if a.fault=='folder' and tree.findtext('.//ObjectID')=='0':
            rows=['<container id="sub"/>']
            total=1
        else:
            for i in range(start,min(total,start+limit)):
                host='http://192.0.2.1' if a.fault=='evil' else f'http://127.0.0.1:{self.server.server_port}'
                def res(ext,pn,size):
                    attr='' if a.fault=='unknown' else f'size="{2**32+123 if a.fault=="huge" else size}"'
                    return f'<res {attr} protocolInfo="http-get:*:application/octet-stream:PANASONIC.COM_PN={pn}">{host}/{i}.{ext}?rev={serial}</res>'
                resources=res('jpg','CAM_TN',len(jpg))+res('jpg','CAM_ORG',len(jpg))+res('rw2','CAM_RAW_JPG',len(raw))+res('mp4','CAM_AVC_MP4_ORG',len(mp4))
                rows.append(f'<item id="{i}"><dc:title>../../P{i}.JPG</dc:title><dc:date>2026-01-01</dc:date>{resources}</item>')
        didl='<DIDL-Lite xmlns:dc="urn:dc">'+''.join(rows)+'</DIDL-Lite>'
        self.reply(f'<s:Envelope xmlns:s="urn:soap"><Result>{html.escape(didl)}</Result><NumberReturned>{len(rows)}</NumberReturned><TotalMatches>{total}</TotalMatches></s:Envelope>')
if __name__=='__main__':
    args=argparse.ArgumentParser()
    args.add_argument('--port',type=int,default=18765)
    args.add_argument('--fault',default='none')
    args.add_argument('--count',type=int,default=1050)
    a=args.parse_args()
    with CameraServer(**vars(a)) as server:
        if a.port == 0:
            print(server.server_port,flush=True)
        server.serve_forever()
