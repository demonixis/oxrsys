// SPDX-License-Identifier: MPL-2.0

package com.oculus;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbManager;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.util.Log;

import java.util.HashMap;

/**
 * Wrapper around android.app.NativeActivity for Meta Quest VR runtime.
 *
 * The Quest runtime checks the activity class name to determine VR focus handling.
 * Using com.oculus.NativeActivity matches the pattern used by Meta's own SDK samples.
 */
public class NativeActivity extends android.app.NativeActivity
{
    private static final String TAG = "OXRSys-NativeActivity";
    private static final String ACTION_USB_PERMISSION = "net.demonixis.oxrsys.android.USB_PERMISSION";
    // OXRSys Home's fixed headset address on the USB network link (UsbNetworkLink.h).
    private static final String USB_NETWORK_HEADSET_ADDRESS = "192.168.42.2";

    private UsbManager usbManager;
    private PendingIntent usbPermissionIntent;
    private boolean usbReceiverRegistered = false;
    private ConnectivityManager connectivityManager;
    private Network usbNetwork; // Only touched on the network callback thread.
    private WifiManager.WifiLock wifiLock;
    private WifiManager.MulticastLock multicastLock;

    static
    {
        // NativeActivity loads the library itself, but JNI only resolves Java native methods in
        // libraries loaded through System.loadLibrary.
        System.loadLibrary("oxrsys_android");
    }

    private static native void nativeSetUsbNetwork(long networkHandle);

    /**
     * Reports the USB network (CDC-NCM) link's Ethernet network to the native client, which binds
     * its sockets to it: the link has no gateway, so the Quest's default network stays Wi-Fi.
     */
    private final ConnectivityManager.NetworkCallback usbNetworkCallback =
        new ConnectivityManager.NetworkCallback()
    {
        @Override
        public void onLinkPropertiesChanged(Network network, LinkProperties linkProperties)
        {
            // The request matches any Ethernet network, such as a USB Ethernet adapter on the LAN;
            // only the cable link carries the headset's fixed address.
            boolean isUsbLink = false;
            for (LinkAddress address : linkProperties.getLinkAddresses())
            {
                isUsbLink |= USB_NETWORK_HEADSET_ADDRESS.equals(address.getAddress().getHostAddress());
            }
            if (isUsbLink && !network.equals(usbNetwork))
            {
                Log.i(TAG, "USB network available: " + network);
                usbNetwork = network;
                nativeSetUsbNetwork(network.getNetworkHandle());
            }
            else if (!isUsbLink && network.equals(usbNetwork))
            {
                onLost(network);
            }
        }

        @Override
        public void onLost(Network network)
        {
            if (network.equals(usbNetwork))
            {
                Log.i(TAG, "USB network lost: " + network);
                usbNetwork = null;
                nativeSetUsbNetwork(0);
            }
        }
    };

    private final BroadcastReceiver usbReceiver = new BroadcastReceiver()
    {
        @Override
        public void onReceive(Context context, Intent intent)
        {
            String action = intent.getAction();
            if (ACTION_USB_PERMISSION.equals(action))
            {
                handleUsbPermissionResult(intent);
            }
            else if (UsbManager.ACTION_USB_DEVICE_ATTACHED.equals(action))
            {
                Log.i(TAG, "USB attach intent received: " + action);
                probeUsbPermissionTargets(intent);
            }
            else if (UsbManager.ACTION_USB_DEVICE_DETACHED.equals(action))
            {
                Log.i(TAG, "USB detach intent received: " + action);
            }
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState)
    {
        Log.i(TAG, "onCreate");
        initializeWifiLocks();
        initializeUsbPermissionHandling();
        registerUsbNetworkCallback();
        super.onCreate(savedInstanceState);
        probeUsbPermissionTargets(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent)
    {
        Log.i(TAG, "onNewIntent");
        super.onNewIntent(intent);
        setIntent(intent);
        probeUsbPermissionTargets(intent);
    }

    @Override
    protected void onResume()
    {
        Log.i(TAG, "onResume");
        super.onResume();
        acquireWifiLocks();
        probeUsbPermissionTargets(getIntent());
    }

    @Override
    protected void onPause()
    {
        Log.i(TAG, "onPause");
        releaseWifiLocks();
        super.onPause();
    }

    @Override
    protected void onDestroy()
    {
        Log.i(TAG, "onDestroy");
        if (usbReceiverRegistered)
        {
            unregisterReceiver(usbReceiver);
            usbReceiverRegistered = false;
        }
        if (connectivityManager != null)
        {
            connectivityManager.unregisterNetworkCallback(usbNetworkCallback);
            connectivityManager = null;
            nativeSetUsbNetwork(0);
        }
        super.onDestroy();
    }

    /**
     * Keeps Wi-Fi out of power save while the app streams or discovers: power-save beacon
     * intervals add latency and burst loss, and can filter the runtime's broadcast beacon.
     */
    private void initializeWifiLocks()
    {
        WifiManager wifiManager = (WifiManager)getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        if (wifiManager == null)
        {
            Log.w(TAG, "WifiManager unavailable; Wi-Fi locks disabled");
            return;
        }
        wifiLock = wifiManager.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, TAG);
        wifiLock.setReferenceCounted(false);
        multicastLock = wifiManager.createMulticastLock(TAG);
        multicastLock.setReferenceCounted(false);
    }

    private void acquireWifiLocks()
    {
        if (wifiLock != null)
        {
            wifiLock.acquire();
            multicastLock.acquire();
            Log.i(TAG, "Wi-Fi low-latency and multicast locks acquired");
        }
    }

    private void releaseWifiLocks()
    {
        if (wifiLock != null)
        {
            wifiLock.release();
            multicastLock.release();
            Log.i(TAG, "Wi-Fi locks released");
        }
    }

    private void initializeUsbPermissionHandling()
    {
        usbManager = (UsbManager)getSystemService(Context.USB_SERVICE);
        Intent permissionIntent = new Intent(ACTION_USB_PERMISSION).setPackage(getPackageName());
        int pendingIntentFlags = PendingIntent.FLAG_UPDATE_CURRENT;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S)
        {
            pendingIntentFlags |= PendingIntent.FLAG_MUTABLE;
        }
        usbPermissionIntent = PendingIntent.getBroadcast(this, 0, permissionIntent, pendingIntentFlags);

        IntentFilter filter = new IntentFilter(ACTION_USB_PERMISSION);
        filter.addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED);
        filter.addAction(UsbManager.ACTION_USB_DEVICE_DETACHED);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
        {
            registerReceiver(usbReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        }
        else
        {
            registerReceiver(usbReceiver, filter);
        }
        usbReceiverRegistered = true;
    }

    private void registerUsbNetworkCallback()
    {
        connectivityManager = (ConnectivityManager)getSystemService(Context.CONNECTIVITY_SERVICE);
        // The link carries no internet, so do not require the INTERNET capability.
        NetworkRequest request = new NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build();
        connectivityManager.registerNetworkCallback(request, usbNetworkCallback);
    }

    private void probeUsbPermissionTargets(Intent launchIntent)
    {
        if (usbManager == null || usbPermissionIntent == null)
        {
            Log.w(TAG, "UsbManager unavailable; cannot request USB permission");
            return;
        }

        boolean requestedPermission = false;
        UsbDevice attachedDevice = launchIntent != null
            ? launchIntent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
            : null;
        if (attachedDevice != null)
        {
            requestedPermission |= requestDevicePermissionIfNeeded(attachedDevice, "intent");
        }

        HashMap<String, UsbDevice> devices = usbManager.getDeviceList();
        if (devices != null)
        {
            for (UsbDevice device : devices.values())
            {
                requestedPermission |= requestDevicePermissionIfNeeded(device, "enumeration");
            }
        }

        if (!requestedPermission)
        {
            Log.i(TAG, "No UsbManager device target needs permission. "
                    + "ADB reverse USB streaming does not require an app USB permission dialog.");
        }
    }

    private boolean requestDevicePermissionIfNeeded(UsbDevice device, String source)
    {
        Log.i(TAG, "USB device from " + source + ": name=" + device.getDeviceName()
                + " vendor=0x" + Integer.toHexString(device.getVendorId())
                + " product=0x" + Integer.toHexString(device.getProductId())
                + " class=" + device.getDeviceClass());
        if (usbManager.hasPermission(device))
        {
            Log.i(TAG, "USB device permission already granted: " + device.getDeviceName());
            return false;
        }

        Log.i(TAG, "Requesting USB device permission: " + device.getDeviceName());
        usbManager.requestPermission(device, usbPermissionIntent);
        return true;
    }

    private void handleUsbPermissionResult(Intent intent)
    {
        boolean granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false);
        UsbDevice device = intent.getParcelableExtra(UsbManager.EXTRA_DEVICE);
        if (device != null)
        {
            Log.i(TAG, "USB device permission result: granted=" + granted
                    + " name=" + device.getDeviceName());
        }
        else
        {
            Log.i(TAG, "USB permission result without device: granted=" + granted);
        }
    }
}
