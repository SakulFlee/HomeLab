<?php

namespace App\StepFunction;

use App\Step;

function Setup()
{
    global $twig, $automate_without_js, $request;

    $requested_config_file = '';

    if (isset($_GET['config'])) {
        $filename = basename($_GET['config']);
        // Upstream only checks the relative "data/configurations/" path. The
        // Docker layout mounts the configurations at /app/configurations, so
        // the headless ?config=... URL never found them even though the UI
        // dropdown did. Check both, preferring the mounted path.
        $candidates = array(
            '/app/configurations/' . $filename,
            'data/configurations/' . $filename,
        );
        foreach ($candidates as $candidate) {
            if (file_exists($candidate)) {
                $requested_config_file = $candidate;
                break;
            }
        }

        if ($requested_config_file === '') {
            echo $twig->render(
                'error.twig',
                array(
                    'error_header' => 'Could not find the configuration',
                    'error_message' => 'The configuration \'' . $filename . '\' couldn\'t be found in /app/configurations or data/configurations.'
                )
            );
            return;
        }

        if ($automate_without_js) {
            $request->request->set('data_collect_mode', $requested_config_file);
            return Step::STEP1_COLLECTING_DATA;
        }
    }

    $configuration_files = array();
    $dirs = array('/app/configurations', 'data/configurations');
    foreach ($dirs as $dir) {
        if (file_exists($dir)) {
            $configuration_files = array_merge(
                $configuration_files,
                preg_filter('/^/', $dir . DIRECTORY_SEPARATOR, array_diff(scandir($dir), array('.', '..')))
            );
        }
    }

    echo $twig->render('setup.twig', array(
        'files' => $configuration_files,
        'requested_config_file' => $requested_config_file,
        'next_step' => Step::STEP1_COLLECTING_DATA,
    ));

    return Step::DONE;
}
