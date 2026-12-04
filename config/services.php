<?php

return [

    /*
    |--------------------------------------------------------------------------
    | Third Party Services
    |--------------------------------------------------------------------------
    |
    | This file is for storing the credentials for third party services such
    | as Mailgun, Postmark, AWS and more. This file provides the de facto
    | location for this type of information, allowing packages to have
    | a conventional file to locate the various service credentials.
    |
    */

    'postmark' => [
        'token' => env('POSTMARK_TOKEN'),
    ],

    'ses' => [
        'key' => env('AWS_ACCESS_KEY_ID'),
        'secret' => env('AWS_SECRET_ACCESS_KEY'),
        'region' => env('AWS_DEFAULT_REGION', 'us-east-1'),
    ],

    'resend' => [
        'key' => env('RESEND_KEY'),
    ],

    'stanza' => [
        // Fallback recipient for scholar sale notifications when a work
        // has no scholar_email on file (the seeded catalog).
        'notify_email' => env('STANZA_NOTIFY_EMAIL'),
    ],

    'paypal' => [
        'mode' => env('PAYPAL_MODE', 'sandbox'),
        'client_id' => env('PAYPAL_CLIENT_ID'),
        'client_secret' => env('PAYPAL_CLIENT_SECRET'),
        'base_url' => env('PAYPAL_API_BASE'),
    ],

    'ai' => [
        'api_key' => env('AI_API_KEY'),
        'base_url' => env('AI_API_BASE_URL', 'https://api.openai.com/v1'),
        'model' => env('AI_MODEL', 'gpt-4o-mini'),
    ],

    'base' => [
        'rpc_url' => env('BASE_RPC_URL', 'https://mainnet.base.org'),
        'license_registry_address' => env('LICENSE_REGISTRY_ADDRESS'),
        // 60% scholar / 40% treasury split (D'Vaughn ruling Dec 4, 2026).
        // When LICENSE_SPLITTER_ADDRESS is set, 1Click quotes pay the splitter
        // contract the full license price and SettleLicense calls split() after
        // recording. Unset = legacy direct-to-scholar behavior.
        'license_splitter_address' => env('LICENSE_SPLITTER_ADDRESS'),
        'treasury_address' => env('TREASURY_ADDRESS', '0x0f166D7631350dE1F9c4190dEA4fAE9565B19231'),
        'scholar_share_bps' => (int) env('SCHOLAR_SHARE_BPS', 6000),
    ],

    'slack' => [
        'notifications' => [
            'bot_user_oauth_token' => env('SLACK_BOT_USER_OAUTH_TOKEN'),
            'channel' => env('SLACK_BOT_USER_DEFAULT_CHANNEL'),
        ],
    ],

];
