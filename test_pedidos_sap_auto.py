"""Pruebas aisladas del ajuste y disparo de la sincronización diaria SAP."""

import unittest
from unittest.mock import Mock, patch

from api import appOMEGAS as orders


class FakeCursor:
    def __init__(self, row=None):
        self.row = row
        self.rowcount = 1
        self.statements = []

    def execute(self, sql, params=()):
        self.statements.append((sql, params))
        return self

    def fetchone(self):
        return self.row

    def fetchall(self):
        return []


class FakeConnection:
    def __init__(self, cursor):
        self.fake_cursor = cursor

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def cursor(self):
        return self.fake_cursor


class PedidosSapAutoTests(unittest.TestCase):
    def setUp(self):
        self.client = orders.app.test_client()

    def test_sap_environment_defaults_to_qua_and_requires_explicit_prd(self):
        self.assertEqual(orders.seleccionar_entorno_sap_pedidos('1', ''), 'QUA')
        self.assertEqual(orders.seleccionar_entorno_sap_pedidos('1', 'PRE'), 'PRE')
        self.assertEqual(orders.seleccionar_entorno_sap_pedidos('0', ''), 'PRD')
        self.assertEqual(orders.seleccionar_entorno_sap_pedidos('0', 'PRD'), 'PRD')
        with self.assertRaises(ValueError):
            orders.seleccionar_entorno_sap_pedidos('1', 'PRD')
        with self.assertRaises(ValueError):
            orders.seleccionar_entorno_sap_pedidos('0', 'QUA')

    def test_rejects_invalid_time_without_database_access(self):
        with patch.object(orders, 'ConexionODBCCZ') as connect:
            response = self.client.post('/api/pedidos-sap/configuracion-automatica',
                                        json={'enabled': True, 'time': '25:00',
                                              'user': '123', 'password': 'test'})
            self.assertEqual(response.status_code, 400)
            connect.assert_not_called()

    def test_saves_valid_configuration_after_credential_check(self):
        cursor = FakeCursor((1, '02:30', 6, None, None, None, 0, None, None, None, None))
        with patch.object(orders, 'ConexionODBCCZ', return_value=FakeConnection(cursor)), \
             patch.object(orders, 'buscar_usuario_cz', return_value=(1, '123', 'User', 'hash', 5, None)), \
             patch.object(orders, 'verificar_password_usuario', return_value=True):
            response = self.client.post('/api/pedidos-sap/configuracion-automatica',
                                        json={'enabled': True, 'time': '02:30', 'interval_hours': 6,
                                              'user': '123', 'password': 'test'})
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response.get_json()['enabled'])
        self.assertEqual(cursor.statements[0][1], (1, '02:30', 6))

    def test_worker_claims_once_and_records_result(self):
        cursor = FakeCursor(('00:00:00', 6))
        with orders.app.app_context():
            response = orders.jsonify({'success': True, 'mensaje': 'Guardados 2 pedidos.'})
        with patch.object(orders, 'ConexionODBCCZ', return_value=FakeConnection(cursor)), \
             patch.object(orders, '_cargar_pedidos_activos_para_sap', return_value=['1', '2']) as load, \
             patch.object(orders, '_ejecutar_sincronizacion_pedidos_sap', return_value=(response, 200)) as sync, \
             patch.object(orders.time, 'sleep', side_effect=StopIteration):
            with self.assertRaises(StopIteration):
                orders.auto_sync_pedidos_sap_loop()
        load.assert_called_once_with(solo_nuevos=True)
        sync.assert_called_once()
        self.assertEqual(sync.call_args.args, (['1', '2'], 'automática'))
        self.assertIn('progress_callback', sync.call_args.kwargs)
        self.assertIn('cancel_event', sync.call_args.kwargs)
        self.assertTrue(any('last_attempt_date' in sql for sql, _ in cursor.statements))
        self.assertEqual(cursor.statements[-1][1][0], 'SUCCESS')

    def test_worker_records_cancelled_status(self):
        cursor = FakeCursor(('00:00:00', 6))
        with orders.app.app_context():
            response = orders.jsonify({
                'success': False,
                'cancelled': True,
                'mensaje': 'Consulta cancelada. Progreso parcial: 10/20 pedidos consultados.',
            })

        def fake_sync(*args, **kwargs):
            self.assertIn('cancel_event', kwargs)
            kwargs['cancel_event'].set()
            return response, 200

        with patch.object(orders, 'ConexionODBCCZ', return_value=FakeConnection(cursor)), \
             patch.object(orders, '_cargar_pedidos_activos_para_sap', return_value=['1', '2']) as load, \
             patch.object(orders, '_ejecutar_sincronizacion_pedidos_sap', side_effect=fake_sync), \
             patch.object(orders.time, 'sleep', side_effect=StopIteration):
            with self.assertRaises(StopIteration):
                orders.auto_sync_pedidos_sap_loop()

        load.assert_called_once_with(solo_nuevos=True)
        self.assertEqual(cursor.statements[-1][1][0], 'CANCELLED')

    def test_incremental_loader_skips_orders_already_saved_in_database(self):
        cursor = FakeCursor()
        with patch.object(orders, 'ConexionODBCCZ', return_value=FakeConnection(cursor)):
            self.assertEqual(orders._cargar_pedidos_activos_para_sap(solo_nuevos=True), [])
        sql = cursor.statements[0][0]
        self.assertIn('NOT EXISTS', sql)
        self.assertIn('OB.pedidos_exportados', sql)
        self.assertIn('TRY_CONVERT(BIGINT', sql)

    def test_auto_sync_cancel_endpoint_sets_the_active_run_event(self):
        slot = orders.datetime(2026, 12, 2, 14, 0)
        event = orders.threading.Event()
        cursor = FakeCursor((slot, 'RUNNING'))
        with patch.object(orders, 'ConexionODBCCZ', return_value=FakeConnection(cursor)), \
             patch.dict(orders.SAP_ORDER_CHARS_AUTO_CANCEL_EVENTS, {slot: event}, clear=True):
            response = self.client.post('/api/pedidos-sap/configuracion-automatica/cancelar')
        self.assertEqual(response.status_code, 202)
        self.assertTrue(response.get_json()['success'])
        self.assertTrue(event.is_set())
        self.assertIn('last_status = N\'CANCELLING\'', cursor.statements[-1][0])

    def test_cancel_stops_before_querying_the_next_batch(self):
        cancel_event = orders.threading.Event()
        queried_batches = []
        stages = []

        def fake_sap_response(*args, **kwargs):
            documents = kwargs['json']['sales_documents']
            queried_batches.append(documents)
            response = Mock(status_code=200)
            response.json.return_value = {
                'success': True,
                'processed_sales_documents': documents,
                'rows': [
                    {'sales_document': document, 'material': 'TEST',
                     'characteristic_name': 'GRP_HSK_TYPE', 'characteristic_value': 'LH'}
                    for document in documents
                ],
            }
            return response

        def record_progress(progress, stage, remaining, total):
            stages.append(stage)
            if stage.startswith('Lote 1/3 guardado y confirmado en BBDD'):
                cancel_event.set()

        with orders.app.app_context(), \
             patch.object(orders, 'SAP_ORDER_CHARS_URL', 'https://sap.test/order-chars'), \
             patch.object(orders, 'SAP_ORDER_CHARS_USER', 'test-user'), \
             patch.object(orders, 'SAP_ORDER_CHARS_PASSWORD', 'test-password'), \
             patch.object(orders, 'SAP_ORDER_CHARS_CLIENT', '100'), \
             patch.object(orders, 'SAP_ORDER_CHARS_TEST_MODE', False), \
             patch.object(orders, 'SAP_ORDER_CHARS_TEST_DRY_RUN', False), \
             patch.object(orders.requests, 'post', side_effect=fake_sap_response), \
             patch.object(orders, '_guardar_caracteristicas_sap') as writer:
            response, status = orders._ejecutar_sincronizacion_pedidos_sap(
                [str(index) for index in range(1, 22)],
                'automática',
                progress_callback=record_progress,
                cancel_event=cancel_event,
            )

        result = response.get_json()
        self.assertEqual(status, 200)
        self.assertTrue(result['cancelled'])
        self.assertEqual(len(queried_batches), 1)
        self.assertEqual(len(queried_batches[0]), 10)
        self.assertEqual(result['pedidos_consultados'], 10)
        self.assertEqual(result['pedidos_pendientes'], 11)
        writer.assert_called_once()
        self.assertTrue(any('Cancelada' in stage or 'cancelada' in stage.lower() for stage in stages))

    def test_sap_dry_run_splits_101_orders_without_sql_write(self):
        batch_sizes = []
        clients = []

        def fake_sap_response(*args, **kwargs):
            documents = kwargs['json']['sales_documents']
            batch_sizes.append(len(documents))
            clients.append(kwargs['params']['sap-client'])
            response = Mock(status_code=200)
            response.json.return_value = {
                'success': True,
                'processed_sales_documents': documents,
                'rows': [
                    {'sales_document': document, 'material': 'TEST',
                     'characteristic_name': 'GRP_HSK_TYPE', 'characteristic_value': 'LH'}
                    for document in documents
                ],
            }
            return response

        with orders.app.app_context(), \
             patch.object(orders, 'SAP_ORDER_CHARS_URL', 'https://sap.test/order-chars'), \
             patch.object(orders, 'SAP_ORDER_CHARS_USER', 'test-user'), \
             patch.object(orders, 'SAP_ORDER_CHARS_PASSWORD', 'test-password'), \
             patch.object(orders, 'SAP_ORDER_CHARS_CLIENT', '100'), \
             patch.object(orders, 'SAP_ORDER_CHARS_ENVIRONMENT', 'QUA'), \
             patch.object(orders, 'SAP_ORDER_CHARS_TEST_MODE', True), \
             patch.object(orders, 'SAP_ORDER_CHARS_TEST_DRY_RUN', True), \
             patch.object(orders.requests, 'post', side_effect=fake_sap_response), \
             patch.object(orders, '_guardar_caracteristicas_sap') as writer, \
             patch.object(orders, 'ConexionODBCCZ', side_effect=AssertionError('SQL access forbidden')):
            response, status = orders._ejecutar_sincronizacion_pedidos_sap(
                [str(index) for index in range(1, 102)], 'test-sin-escritura'
            )
        self.assertEqual(status, 200)
        self.assertEqual(batch_sizes, [10] * 10 + [1])
        self.assertEqual(clients, ['100'] * 11)
        self.assertEqual(response.get_json()['pedidos_procesados'], 101)
        self.assertEqual(response.get_json()['registros_preparados'], 101)
        self.assertFalse(response.get_json()['escritura_sql'])
        writer.assert_not_called()

    def test_qua_without_verified_url_cannot_contact_prd(self):
        with orders.app.app_context(), \
             patch.object(orders, 'SAP_ORDER_CHARS_ENVIRONMENT', 'QUA'), \
             patch.object(orders, 'SAP_ORDER_CHARS_URL', ''), \
             patch.object(orders.requests, 'post') as post, \
             patch.object(orders, '_guardar_caracteristicas_sap') as writer:
            response, status = orders._ejecutar_sincronizacion_pedidos_sap(['36038'], 'test-QUA')
        self.assertEqual(status, 503)
        self.assertFalse(response.get_json()['success'])
        post.assert_not_called()
        writer.assert_not_called()

    def test_qua_profile_imports_to_database_with_mocked_sap(self):
        response_sap = Mock(status_code=200)
        response_sap.json.return_value = {
            'success': True,
            'processed_sales_documents': ['36038'],
            'rows': [{'sales_document': '36038', 'material': 'TEST',
                      'characteristic_name': 'GRP_HSK_TYPE', 'characteristic_value': 'LH'}],
        }
        with orders.app.app_context(), \
             patch.object(orders, 'SAP_ORDER_CHARS_ENVIRONMENT', 'QUA'), \
             patch.object(orders, 'SAP_ORDER_CHARS_URL', 'https://sap.test/order-chars'), \
             patch.object(orders, 'SAP_ORDER_CHARS_USER', 'test-user'), \
             patch.object(orders, 'SAP_ORDER_CHARS_PASSWORD', 'test-password'), \
             patch.object(orders, 'SAP_ORDER_CHARS_CLIENT', '100'), \
             patch.object(orders, 'SAP_ORDER_CHARS_TEST_MODE', False), \
             patch.object(orders.requests, 'post', return_value=response_sap), \
             patch.object(orders, '_guardar_caracteristicas_sap') as writer:
            response, status = orders._ejecutar_sincronizacion_pedidos_sap(['36038'], 'test-QUA')
        self.assertEqual(status, 200)
        self.assertTrue(response.get_json()['success'])
        writer.assert_called_once()


if __name__ == '__main__':
    unittest.main()
