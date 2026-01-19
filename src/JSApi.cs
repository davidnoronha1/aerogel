using ChromeProtocol.Domains;
using Microsoft.Extensions.Logging;

namespace Aerogel
{
  partial class BrowserConn
  {
    private string JSApiSource = """
      console.log(
       "%c🦆 DUCKTAPE API LOADED",
       "font-size: 32px; font-weight: bold; color: #FF7F50;"
       );
           window["🦆"] = {
      outbox: [],
      callbacks: {},
      blobStore: [],
      nBlobId: 0,
      nId: 0,
      callFn(name, params) {
        const tkn = this.nId++;
        const blobTkn = this.nBlobId++;
        this.blobStore.push(new Blob([ params ]));
        this.outbox.push({ tkn: tkn, fn: name, msg: blobTkn, kind: 2 })
        window["🦆💬"]("recv");
        return new Promise((res) => {
          window["🦆"].callbacks[tkn.toString()] = res;
        })
      },
      send(msg) {
        const tkn = this.nId++;
        this.outbox.push({ tkn: tkn, msg: msg, kind: 0 });
        window["🦆💬"]("recv");
        return new Promise((res) => {
          window["🦆"].callbacks[tkn.toString()] = res;
        });
      },
      recv(data) {
        console.log(`[🦆] Recieved from native ${data}`)
        const tkn = data.tkn;
        const resp = data.msg;
        const buffer = Uint8Array.from(atob(resp), c => c.charCodeAt(0))
        window["🦆"].callbacks[tkn.toString()](buffer);
        delete window["🦆"].callbacks[tkn.toString()];
      },
      fcallFn(name, params) {
        const tkn = this.nId++;
        this.outbox.push({ tkn: tkn, fn: name, msg: params, kind: 3 });
        window["🦆💬"]("recv");
        return new Promise((res) => {
          window["🦆"].callbacks[tkn.toString()] = res;
        });
      },
      xcallFn(name, params) {
        const tkn = this.nId++;
        this.outbox.push({ tkn: tkn, fn: name, msg: params, kind: 4 });
        window["🦆💬"]("recv");
        return new Promise((res) => {
          window["🦆"].callbacks[tkn.toString()] = res;
        });
      },
      };
      window["🦆💬"]('ready');
      setTimeout(() => {
        document.dispatchEvent(new CustomEvent("DUCKApiLoaded"));
        document.addEventListener("DOMContentLoaded", () => {
          if (Object.hasOwn(window, "on-🦆")) {
              window["on-🦆"]()
          }
        });
      }, 1000);
      """;

    void RegisterBinding()
    {
      _pageClient.SubscribeAsync<Runtime.BindingCalled>(async ret =>
      {
        var payload = ret.Payload;
        // _logger.LogDebug("Received binding call: {Payload}", payload);
        switch (payload.Trim())
        {
          case "recv":
            await RecieveNewWorkItem();
            break;
          case "ready":
            _logger.LogInformation("DUCK API is ready in the browser.");
            break;
          default:
            _logger.LogWarning("Unknown binding call received: {Payload}", payload);
            break;
        }
      });
    }
  }
}