// SPDX-License-Identifier: MPL-2.0

package com.oculus;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiManager;
import android.os.Bundle;
import android.util.Log;

/**
 * Wrapper around android.app.NativeActivity for Meta Quest VR runtime.
 *
 * The Quest runtime checks the activity class name to determine VR focus handling.
 * Using com.oculus.NativeActivity matches the pattern used by Meta's own SDK samples.
 */
public class NativeActivity extends android.app.NativeActivity
{
    private QuestAudio gameAudio;
    private static final String TAG = "OXRSys-NativeActivity";
    // OXRSys Home's fixed headset address on the USB network link (UsbNetworkLink.h).
    private static final String USB_NETWORK_HEADSET_ADDRESS = "192.168.42.2";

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

    @Override
    protected void onCreate(Bundle savedInstanceState)
    {
        Log.i(TAG, "onCreate");
        initializeWifiLocks();
        registerUsbNetworkCallback();
        super.onCreate(savedInstanceState);
    }

    @Override
    protected void onResume()
    {
        Log.i(TAG, "onResume");
        super.onResume();
        if (getPackageName().endsWith(".dual") && gameAudio == null)
        {
            gameAudio = new QuestAudio();
            gameAudio.start();
        }
        acquireWifiLocks();
    }

    @Override
    protected void onPause()
    {
        Log.i(TAG, "onPause");
        if (gameAudio != null)
        {
            gameAudio.close();
            gameAudio = null;
        }
        releaseWifiLocks();
        super.onPause();
    }

    @Override
    protected void onDestroy()
    {
        Log.i(TAG, "onDestroy");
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

    private void registerUsbNetworkCallback()
    {
        connectivityManager = (ConnectivityManager)getSystemService(Context.CONNECTIVITY_SERVICE);
        if (connectivityManager == null)
        {
            Log.w(TAG, "ConnectivityManager unavailable; USB network discovery disabled");
            return;
        }
        // The link carries no internet, so do not require the INTERNET capability.
        NetworkRequest request = new NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .build();
        connectivityManager.registerNetworkCallback(request, usbNetworkCallback);
    }
}
