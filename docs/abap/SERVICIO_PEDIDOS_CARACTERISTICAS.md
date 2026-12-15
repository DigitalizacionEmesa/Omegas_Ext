# Sincronización de características de pedidos con SAP

## Alcance

La pantalla de Omegas ofrece dos opciones:

- **Sincronización automática SAP** selecciona primero los pedidos de MAPEX en `OB.PedidosCabecera` con `FechaEntrega` desde hoy hasta el límite configurado, ambos inclusive. Envía sus números a SAP en grupos de hasta 10 mediante el contrato manual `sales_documents`. Guarda las características con la misma lógica de reemplazo que la importación manual y registra cada pedido confirmado por SAP, también cuando no devuelve características.
- **Sincronizar pedidos con SAP** (operación manual por lista) conserva el envío de `NumeroPedido` concretos al servicio.
- **Sincronizar lista de pedidos** recibe un Excel `.xlsx` o CSV del usuario, extrae los números de pedido y consulta solo esos documentos en SAP. Reconoce encabezados como `Doc.vtas`, `Sales document`, `Pedido`, `NumeroPedido` o `VBELN`; también acepta una lista sin encabezado en la primera columna.

Ambas opciones comparten la consulta, validación y persistencia de características. La opción con archivo evita consultar pedidos que no están en la lista proporcionada.

El botón de archivo envía `multipart/form-data` al endpoint Omegas `/api/sincronizar-pedidos-sap-archivo`, en el campo `archivo`. Se admiten `.xlsx` y `.csv`; la cabecera del pedido puede ser `Doc.vtas`, `Sales document`, `Pedido`, `NumeroPedido` o `VBELN`. Si no reconoce una cabecera, toma los valores de la primera columna. Los duplicados se eliminan antes de consultar SAP.

El backend automático usa la fecha de entrega que MAPEX ya importó en `OB.PedidosCabecera.FechaEntrega` para buscar pedidos pendientes desde hoy hasta la fecha elegida, ambas inclusive. Después consulta sus números en SAP en grupos de hasta 10 y guarda la respuesta con la misma rutina usada por la importación manual. Los pedidos confirmados quedan en `OB.PedidosSapSyncOrders`; así se evita volver a consultar pedidos sin características. Si SAP falla o se cancela un lote, los pedidos de ese lote no se registran como completados y se reintentan en el siguiente turno.

El origen MAPEX es `mapexbp.his_wam_pedido_cliente.FechaEntrega`; `sync_pending_orders()` copia ese valor a `DataLakeSCCZ.OB.PedidosCabecera.FechaEntrega`, que es la columna consultada por la autosync.

No se modifica el reporte `ZSDR_ORDCHAR`. El nuevo endpoint lee `VBAK`/`VBAP` por los `VBELN` recibidos y usa `VC_I_GET_CONFIGURATION`, como el reporte existente. El resultado tiene solo estas cuatro columnas: pedido, material, nombre de característica y valor.

## Características guardadas

Se replica el criterio de `es_caracteristica_relevante` de `/api/importar-pedidos`:

- `GRP_HSK_TYPE`: cualquier valor no vacío, incluido `LH` y valores distintos de `LH`.
- Con valor no vacío: `GRP_OMEGA_BRACKET_TYPE_TSD`, `GRP_OMEGA_BRACKET_TYPE_HEAD`, `GRP_OMEGA_BRACKET_TYPE_TRAV`, `GRP_OMEGA_BRACKET_TYPE_PIT`, `GRP_OMEGA_BRACKET_QTY_PIT`, `GRP_TIE_BRACKET_QTY` y `GRP_TIE_BRACKET_TYPE`.
- `GRP_TIE_BRACKET_OPT`: únicamente `Y` o `N`.

La validación se aplica tanto en el handler ABAP como en el backend Omegas.

## Contrato HTTP de descubrimiento directo por fecha de creación

Este contrato queda disponible para consultas que necesiten descubrir directamente documentos SAP por fecha de creación. La autosync programada de Omegas ya no lo usa; obtiene candidatos de MAPEX por `FechaEntrega` y utiliza el contrato por lista.

- Método: `POST`
- Content-Type: `application/json`
- El cliente envía `created_from`, `created_to` (`YYYYMMDD`), `after_sales_document` (cursor opcional) y `page_size` (máximo 10); no envía pedidos.
- El servicio selecciona `VBAK-VBELN` por `VBAK-ERDAT`, pagina de forma ordenada por `VBELN` y lee sus posiciones en `VBAP`.

Petición:

```json
{
  "created_from": "20261130",
  "created_to": "20261203",
  "after_sales_document": "",
  "page_size": 10
}
```

La respuesta conserva las cuatro columnas que consume la importación manual: pedido, material, nombre de característica y valor. Añade `total_sales_documents`, `has_more` y `next_sales_document` para paginar sin saltos. El método ABAP actualizado está en `docs/abap/ZCL_OMEGAS_ORDER_CHARS_DISCOVERY.abap`; también mantiene compatibilidad con el contrato manual `sales_documents`.

## Contrato HTTP manual (lista de documentos)

- Método: `POST`
- Nodo ICF que has creado en PRE bajo `bc`: `/sap/bc/ZZWS_ORDER_CHAR`
- Content-Type: `application/json`
- Autenticación: la configurada para el nodo ICF; Omegas envía Basic Auth si el perfil activo tiene usuario y contraseña.
- Máximo: 10 pedidos por petición SAP.

Petición:

```json
{
  "sales_documents": ["36038", "36039"]
}
```

Respuesta exitosa:

```json
{
  "success": true,
  "message": "Order characteristics retrieved.",
  "processed_sales_documents": ["36038", "36039"],
  "rows": [
    {
      "sales_document": "36038",
      "material": "SCOS59001036",
      "characteristic_name": "GRP_HSK_TYPE",
      "characteristic_value": "LH"
    }
  ]
}
```

`processed_sales_documents` contiene los documentos encontrados en `VBAK`; `rows` contiene solo posiciones configuradas de `VBAP`. En el modo automático, la aplicación usa las filas para insertar únicamente características que todavía no existen. En modo manual por lista conserva el comportamiento del flujo manual configurado.

## Pasos para crear el objeto en SAP PRE

La clase y el nodo ICF se están preparando en PRE. No se debe activar el servicio en productivo hasta que el código esté revisado, probado y transportado con el proceso habitual.

### 1. Crear la clase HTTP en SE24 (o ADT)

1. La clase global creada en SE24 se llama `ZCL_OMEGAS_ORDER_CHARS` y pertenece al paquete `Z001`.
2. En modo por formularios, la clase implementa `IF_HTTP_EXTENSION`; el código se pega en el editor del método `IF_HTTP_EXTENSION~HANDLE_REQUEST`, sin los envoltorios `METHOD`/`ENDMETHOD` que genera SE24.
3. Comprobar la sintaxis y activar la clase. Si hay errores, comprobar la release ABAP, `/UI2/CL_JSON`, la estructura `CONF_OUT` y la firma real de `VC_I_GET_CONFIGURATION` en `SE37`.

### 2. Configurar el nodo ICF en SICF

1. Abrir `SICF` y navegar a `default_host → sap → bc`.
2. Abrir el nodo `ZZWS_ORDER_CHAR` que has creado bajo `bc`.
3. Asignar `ZCL_OMEGAS_ORDER_CHARS` como handler HTTP.
4. Configurar el procedimiento de inicio de sesión según el estándar de Basis.
5. Activar el nodo únicamente en PRE.

El endpoint PRE tendrá una URL de esta forma:

```text
http://EMESApDEVapp:8000/sap/bc/ZZWS_ORDER_CHAR?sap-client=100
```

### 3. Preparar el usuario técnico y accesos

Solicitar a Basis un usuario técnico de solo lectura para el servicio, limitado al mandante y autorizaciones necesarias para consultar documentos de ventas y sus configuraciones. No incluir la contraseña en Git ni en el navegador. Basis debe confirmar la autenticación y el acceso de red desde el servidor de Omegas al host SAP.

### 4. Probar desde SAP PRE

Usar Postman u otra herramienta HTTP desde una estación autorizada. Si SICF requiere autenticación, usar el usuario técnico:

```http
POST http://EMESApDEVapp:8000/sap/bc/ZZWS_ORDER_CHAR?sap-client=100
Content-Type: application/json
Accept: application/json
```

```json
{
  "sales_documents": ["36038"]
}
```

Comprobar que:

1. La respuesta sea HTTP 200 y `success` sea `true`.
2. `processed_sales_documents` incluya `36038` si el pedido existe en SAP.
3. `rows` contenga solo las nueve características permitidas y cuatro campos por fila.
4. Los valores coincidan con `ZSDR_ORDCHAR` para un pedido LH, uno no-LH y ejemplos de brackets/TB/PIT.
5. Un pedido inexistente produzca respuesta válida sin anunciarlo como procesado.
6. Una petición GET sea rechazada con HTTP 405 y una petición POST sin lista con HTTP 400.

La clase no requiere cambios en `ZSDR_ORDCHAR` ni captura la salida ALV.

## Configuración de Omegas

La selección se guarda en `.env`, que no se versiona:

- `SAP_ORDER_CHARS_PROFILE=PRE`: fuerza PRE para una prueba puntual; el `.env` local actual usa el selector QUA/PRD.
- Si `SAP_ORDER_CHARS_PROFILE` está vacío, `SAP_ORDER_CHARS_USE_QUA=1` usa QUA (predeterminado). Cambiar a `0` selecciona PRD explícitamente. `SAP_ORDER_CHARS_PROFILE=PRD` también exige `SAP_ORDER_CHARS_USE_QUA=0`.
- `SAP_ORDER_CHARS_PRE_URL` y `SAP_ORDER_CHARS_PRE_CLIENT` configuran PRE. En local la URL es `http://EMESApDEVapp:8000/sap/bc/ZZWS_ORDER_CHAR` y el mandante es `100`.
- `SAP_ORDER_CHARS_PRD_URL` y `SAP_ORDER_CHARS_PRD_CLIENT` configuran PRD.
- `SAP_ORDER_CHARS_QUA_URL` y `SAP_ORDER_CHARS_QUA_CLIENT` configuran QUA. QUA (SID `QAS`) usa `http://emesapquaapp.intranet.sgemesa.com:8000/sap/bc/zzws_order_char` y el mandante `100`, distintos del host de PRD.
- `SAP_ORDER_CHARS_USER` y `SAP_ORDER_CHARS_PASSWORD` contienen las credenciales comunes; se pueden sobrescribir con variables específicas de PRE, PRD o QUA.

`SAP_ORDER_CHARS_PROFILE=PRE` permite probar el sistema PRE de forma explícita. Para volver a la selección QUA/PRD se deja `SAP_ORDER_CHARS_PROFILE` vacío. El cliente se envía como parámetro `sap-client`. La sincronización completa envía grupos de hasta 10 pedidos, los guarda secuencialmente y no impone timeout HTTP. Las credenciales se cargan desde `.env`; no deben añadirse a Git. El cambio de selector requiere reiniciar el backend.

PRE y QUA permiten consultar SAP e importar las características recibidas en `OB.pedidos_exportados`; QUA sirve para validar el flujo completo. El modo `SAP_ORDER_CHARS_TEST_MODE=1` junto con `SAP_ORDER_CHARS_TEST_DRY_RUN=1` bloquea las escrituras. La selección QUA/PRD sigue controlada por `SAP_ORDER_CHARS_USE_QUA`; cambiar a `0` apunta las consultas a PRD. Si falta `SAP_ORDER_CHARS_QUA_URL`, QUA falla con un error de configuración y no usa la URL de PRD como alternativa.

La importación automática usa una hora de inicio local y un intervalo entero de 1 a 24 horas. Por ejemplo, inicio a las 05:00 e intervalo de 6 horas programa las consultas a las 05:00, 11:00, 17:00 y 23:00. El script idempotente `SQL/ADD_PEDIDOS_SAP_AUTO_SYNC.sql` añade el intervalo y el identificador de cada turno a instalaciones existentes.

La tarea automática toma como fecha final la fecha elegida; si se deja vacía, usa hoy. Selecciona de `OB.PedidosCabecera` los pedidos cuya `FechaEntrega` está entre hoy y esa fecha, ambas inclusive. Excluye los que ya constan en `OB.PedidosSapSyncOrders` y los que ya tienen características de origen SAP en `OB.pedidos_exportados`, y consulta los restantes por lotes de hasta 10. El reemplazo de características y el registro del pedido se confirman juntos en cada lote; así, pedidos válidos sin características no se repiten y los lotes fallidos se reintentan.

El modal permite solicitar la cancelación. La petición SAP ya iniciada debe terminar; si el guardado del grupo ya comenzó, esa transacción se completa. Después no se consulta el siguiente grupo y los grupos previamente confirmados permanecen en la tabla.

## Límites de verificación

- El servicio PRE respondió HTTP 200 en una prueba anterior con 20 pedidos (173 características); el 30-11-2026 devolvió HTTP 500 incluso para un pedido. Ninguna de estas pruebas escribió en SQL.
- La URL de PRD usada temporalmente para QUA devolvió HTTP 404 el 30-11-2026. La IP de aplicación QAS indicada en SAP GUI aceptaba TCP/8000, pero devolvía HTTP 503 desde ICM. El 02-12-2026 se configuró la URL proporcionada para QUA y respondió HTTP 200: 5 pedidos/42 características y 101 pedidos/904 características, en ambos casos sin escritura SQL. La petición masiva de 5.295 pedidos fue rechazada por QUA con HTTP 413. La sincronización se actualizó para enviar y guardar grupos de 10; el flujo completo aún necesita verificación real en QUA.
- La petición masiva anterior agotó el timeout de 60 segundos de SAP. La lista desde Excel permite consultar solo los pedidos necesarios.
- La URL, mandante, autenticación y autorizaciones deben seguir validadas desde el servidor Omegas. `NumeroPedido` se convierte mediante ALPHA en ABAP para buscar `VBAK-VBELN`; la equivalencia se debe confirmar con pedidos reales representativos.
