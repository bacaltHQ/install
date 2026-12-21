Connect your Windows PC to the BacAlt network
=============================================

These files set up Tailscale, the app that connects your PC to BacAlt's
private network. You do this once. It takes about five minutes.


Step 1. Install Tailscale
-------------------------

Download Tailscale for Windows from https://tailscale.com/download/windows
and install it. If it's already installed, go to step 2.


Step 2. Point Tailscale at the BacAlt server
--------------------------------------------

1. Double-click Setup-Tailscale-Server.reg.
2. Windows asks "Do you want to allow this app to make changes to your
   device?" Click Yes.
3. Registry Editor asks if you're sure you want to continue. Click Yes.
4. It says the values were added. Click OK.


Step 3. Sign in
---------------

1. Click the Tailscale icon at the bottom right of the screen, near the
   clock. If you don't see it, click the small up arrow there first.
2. Click "Log in".
3. Your browser opens a Google sign-in page. Sign in with your
   bacalt.bio account.

If Tailscale was already running or signed in before step 2, quit it
first: right-click the Tailscale icon, click Exit, then open Tailscale
from the Start menu. If it's still signed in to another account, click
"Log out" in its menu, then "Log in".

When the Tailscale menu shows your name and "Connected", you're done.


Undo
----

To make Tailscale use its normal server again, double-click
Reset-Tailscale-Server.reg and click Yes to each prompt.


Prefer a guided setup?
----------------------

Open PowerShell (press the Windows key, type PowerShell, press Enter),
paste this line and press Enter. It does all three steps and shows its
progress as it goes:

[Net.ServicePointManager]::SecurityProtocol = 'Tls12'; irm https://raw.githubusercontent.com/bacaltHQ/install/main/tailscale.ps1 | iex
